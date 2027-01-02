import AppKit
import Carbon.HIToolbox
import ExpanderEngine

private final class GroupReparentMenuTarget: NSObject {
    let groupID: UUID
    let parentID: UUID?

    init(groupID: UUID, parentID: UUID?) {
        self.groupID = groupID
        self.parentID = parentID
    }
}

extension SnippetManagerViewController {
    // MARK: - Group actions

    private func group(atOutlineRow row: Int) -> SnippetGroup? {
        guard row >= 0,
              let node = groupOutline.item(atRow: row) as? SidebarNode,
              case .group(let id) = node.key else { return nil }
        return groupTree.group(for: id)
    }

    @objc func addGroup() {
        presentAddGroup(parentID: nil)
    }

    @objc private func addSubgroup() {
        _ = performAddSubgroupCommand()
    }

    private func warnReadOnlyMount(for group: SnippetGroup) {
        DevTypeAlert.warn(
            title: loc.s("mount.readOnly.title"),
            message: loc.s("mount.error.readOnly", group.mountDisplayName ?? group.name),
            window: view.window
        )
    }

    @discardableResult
    func performAddSubgroupCommand() -> Bool {
        guard let parent = group(atOutlineRow: groupOutline.selectedRow),
              groupTree.canAddChild(to: parent.id) else { return false }
        if parent.isReadOnly {
            warnReadOnlyMount(for: parent)
            return false
        }
        if let override = presentAddSubgroupOverrideForTesting {
            override(parent.id)
            return true
        }
        presentAddGroup(parentID: parent.id)
        return true
    }

    func groupParentOptions(for existingGroup: SnippetGroup?) -> [GroupParentOption] {
        var options: [GroupParentOption] = []
        if let existingGroup {
            if groupTree.canReparent(groupID: existingGroup.id, toParent: nil) {
                options.append(
                    GroupParentOption(
                        id: nil,
                        title: loc.s("manager.group.topLevel"),
                        inheritedAffixes: ("", "")
                    )
                )
            }
            for entry in groupTree.flattenedGroupsWithDepth() {
                guard groupTree.canReparent(groupID: existingGroup.id, toParent: entry.group.id) else {
                    continue
                }
                let prefix = entry.depth > 1 ? String(repeating: "  ", count: entry.depth - 1) + "↳ " : ""
                options.append(
                    GroupParentOption(
                        id: entry.group.id,
                        title: prefix + entry.group.name,
                        inheritedAffixes: groupTree.resolvedAffixes(for: entry.group.id)
                    )
                )
            }
        } else {
            options.append(
                GroupParentOption(
                    id: nil,
                    title: loc.s("manager.group.topLevel"),
                    inheritedAffixes: ("", "")
                )
            )
            for entry in groupTree.flattenedGroupsWithDepth() {
                guard groupTree.canAddChild(to: entry.group.id) else { continue }
                let prefix = entry.depth > 1 ? String(repeating: "  ", count: entry.depth - 1) + "↳ " : ""
                options.append(
                    GroupParentOption(
                        id: entry.group.id,
                        title: prefix + entry.group.name,
                        inheritedAffixes: groupTree.resolvedAffixes(for: entry.group.id)
                    )
                )
            }
        }
        return options
    }

    private func presentAddGroup(parentID: UUID?) {
        let inherited = parentID.map { groupTree.resolvedAffixes(for: $0) } ?? ("", "")
        GroupEditorSheet.present(
            from: view.window,
            existing: nil,
            inheritedAffixes: inherited,
            parentOptions: groupParentOptions(for: nil),
            initialParentID: parentID,
            validate: { [weak self] name in
                guard let self else { return nil }
                let clash = self.groups.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                return clash ? self.loc.s("groupeditor.error.duplicate", name) : nil
            },
            completion: { [weak self] draft in
                guard let self, let draft else { return }
                let targetParentID = draft.parentID
                let group = SnippetGroup(
                    name: draft.name,
                    enabled: draft.enabled,
                    symbol: draft.symbol,
                    colorHex: draft.colorHex,
                    includeApps: draft.scope.includeApps,
                    excludeApps: draft.scope.excludeApps,
                    includeWindowTitles: draft.scope.includeWindowTitles,
                    excludeWindowTitles: draft.scope.excludeWindowTitles,
                    includeURLs: draft.scope.includeURLs,
                    excludeURLs: draft.scope.excludeURLs,
                    expansionPolicy: draft.expansionPolicy,
                    caseMode: draft.caseMode,
                    snippets: [],
                    parentID: targetParentID,
                    includeInQuickSearch: draft.includeInQuickSearch,
                    triggerPrefix: draft.triggerPrefix,
                    triggerSuffix: draft.triggerSuffix
                )
                self.mutateValidated(
                    self.loc.s("manager.undo.addGroup"),
                    onCommit: { self.sidebarSelection = .group(group.id) },
                    { groups in
                        if let targetParentID {
                            let tree = SnippetGroupTree(groups: groups)
                            guard tree.canAddChild(to: targetParentID) else { return false }
                        }
                        guard !groups.contains(where: {
                            $0.name.caseInsensitiveCompare(group.name) == .orderedSame
                        }) else { return false }
                        groups.append(group)
                        return true
                    }
                )
            }
        )
    }

    @objc private func editSelectedGroup() {
        guard let group = group(atOutlineRow: groupOutline.selectedRow) else { return }
        if group.isReadOnly {
            warnReadOnlyMount(for: group)
            return
        }
        let inherited = groupTree.inheritedAffixes(for: group.id)
        GroupEditorSheet.present(
            from: view.window,
            existing: group,
            inheritedAffixes: inherited,
            parentOptions: groupParentOptions(for: group),
            initialParentID: group.parentID,
            validate: { [weak self] name in
                guard let self else { return nil }
                let clash = self.groups.contains {
                    $0.id != group.id && $0.name.caseInsensitiveCompare(name) == .orderedSame
                }
                return clash ? self.loc.s("groupeditor.error.duplicate", name) : nil
            },
            validateDraft: { [weak self] draft in
                guard let self else { return nil }
                var simulated = self.groups
                guard let index = simulated.firstIndex(where: { $0.id == group.id }) else { return nil }
                simulated[index].triggerPrefix = draft.triggerPrefix
                simulated[index].triggerSuffix = draft.triggerSuffix
                if simulated[index].parentID != draft.parentID {
                    let preTree = SnippetGroupTree(groups: simulated)
                    guard preTree.canReparent(groupID: group.id, toParent: draft.parentID) else {
                        return self.loc.s("groupeditor.error.invalidParent")
                    }
                    simulated[index].parentID = draft.parentID
                }
                let simulatedTree = SnippetGroupTree(groups: simulated)
                if let first = simulatedTree.triggersExceedingMatchableLimit(inSubtreeOf: group.id).first {
                    return self.loc.s(
                        "groupeditor.error.affixTooLong",
                        first.effectiveTrigger,
                        AbbreviationMatcher.matchableTriggerLimit
                    )
                }
                return nil
            },
            completion: { [weak self] draft in
                guard let self, let draft else { return }
                self.mutateValidated(
                    self.loc.s("manager.undo.editGroup"),
                    onCommit: { self.sidebarSelection = .group(group.id) },
                    { groups in
                        guard let index = groups.firstIndex(where: { $0.id == group.id }),
                              groups[index] == group else { return false }
                        guard !groups.contains(where: {
                            $0.id != group.id
                                && $0.name.caseInsensitiveCompare(draft.name) == .orderedSame
                        }) else { return false }
                        if groups[index].parentID != draft.parentID {
                            let tree = SnippetGroupTree(groups: groups)
                            guard tree.canReparent(groupID: group.id, toParent: draft.parentID) else {
                                return false
                            }
                            groups[index].parentID = draft.parentID
                        }
                        groups[index].name = draft.name
                        groups[index].symbol = draft.symbol
                        groups[index].colorHex = draft.colorHex
                        groups[index].enabled = draft.enabled
                        groups[index].includeInQuickSearch = draft.includeInQuickSearch
                        groups[index].includeApps = draft.scope.includeApps
                        groups[index].excludeApps = draft.scope.excludeApps
                        groups[index].includeWindowTitles = draft.scope.includeWindowTitles
                        groups[index].excludeWindowTitles = draft.scope.excludeWindowTitles
                        groups[index].includeURLs = draft.scope.includeURLs
                        groups[index].excludeURLs = draft.scope.excludeURLs
                        groups[index].expansionPolicy = draft.expansionPolicy
                        groups[index].caseMode = draft.caseMode
                        groups[index].triggerPrefix = draft.triggerPrefix
                        groups[index].triggerSuffix = draft.triggerSuffix
                        let updatedTree = SnippetGroupTree(groups: groups)
                        guard updatedTree.triggersExceedingMatchableLimit(inSubtreeOf: group.id).isEmpty else {
                            return false
                        }
                        return true
                    }
                )
            }
        )
    }

    @objc private func toggleSelectedGroup() {
        guard let group = group(atOutlineRow: groupOutline.selectedRow) else { return }
        if group.isReadOnly {
            warnReadOnlyMount(for: group)
            return
        }
        let groupID = group.id
        mutate(loc.s("manager.undo.toggleGroup")) { groups in
            guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
            groups[index].enabled.toggle()
        }
    }

    @objc private func deleteSelectedGroup() {
        guard let group = group(atOutlineRow: groupOutline.selectedRow) else { return }
        if group.isReadOnly {
            warnReadOnlyMount(for: group)
            return
        }

        guard groups.count > 1 else {
            DevTypeAlert.warn(
                title: loc.s("manager.group.delete.title"),
                message: loc.s("manager.group.delete.last"),
                window: view.window
            )
            return
        }

        let removeGroup: () -> Void = { [weak self] in
            guard let self else { return }
            self.mutateValidated(
                self.loc.s("manager.undo.deleteGroup"),
                onCommit: {
                    if self.selectedGroupID == group.id { self.selectedGroupID = nil }
                }
            ) { groups in
                guard groups.count > 1,
                      let index = groups.firstIndex(where: { $0.id == group.id }),
                      groups[index] == group else { return false }
                let promotedParentID = groups[index].parentID
                groups.remove(at: index)
                for gi in groups.indices where groups[gi].parentID == group.id {
                    groups[gi].parentID = promotedParentID
                }
                return true
            }
        }

        if group.snippets.isEmpty {
            removeGroup()
            return
        }

        // §6.2: was `"%@" contains %d snippet(s)` — a literal "(s)". Now a real
        // plural lookup that collapses to one form in Korean and Japanese.
        DevTypeAlert.present(
            title: loc.s("manager.group.delete.title"),
            message: loc.p(
                "manager.group.delete.message",
                count: group.snippets.count,
                group.name,
                group.snippets.count
            ),
            style: .warning,
            buttons: [
                loc.s("manager.group.delete.move"),
                loc.s("manager.group.delete.all"),
                loc.s("common.cancel")
            ],
            window: view.window
        ) { [weak self] index in
            guard let self else { return }
            switch index {
            case 0:
                // Move snippets into the next available group, then remove this one.
                var destinationID: UUID?
                self.mutateValidated(
                    self.loc.s("manager.undo.deleteGroup"),
                    onCommit: {
                        if self.selectedGroupID == group.id {
                            self.selectedGroupID = destinationID
                        }
                    },
                    { groups in
                        guard let source = groups.firstIndex(where: { $0.id == group.id }),
                              groups[source] == group,
                              let destination = groups.firstIndex(where: { $0.id != group.id })
                        else { return false }
                        let moved = groups[source].snippets
                        let promotedParentID = groups[source].parentID
                        groups.remove(at: source)
                        for gi in groups.indices where groups[gi].parentID == group.id {
                            groups[gi].parentID = promotedParentID
                        }
                        let adjusted = destination > source ? destination - 1 : destination
                        guard groups.indices.contains(adjusted) else { return false }
                        groups[adjusted].snippets.append(contentsOf: moved)
                        destinationID = groups[adjusted].id
                        return true
                    }
                )
            case 1:
                removeGroup()
            default:
                break
            }
        }
    }

    // MARK: - Library actions

    /// §4.6: "Reset Defaults" still requires destructive confirmation and uses the canonical
    /// resource-safe mutation path. It is registered for model-only undo only when the reset did
    /// not change the UUID-to-secret/image projection.
    @objc func resetDefaults() {
        DevTypeAlert.confirm(
            title: loc.s("alert.reset.title"),
            message: loc.s("alert.reset.message"),
            confirmTitle: loc.s("alert.reset.confirm"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            let actionName = self.loc.s("manager.undo.reset")
            let store = self.library
            store.mutationQueue.async { [weak self] in
                let result = store.resetToDefaults()
                let completion = SnippetManagerMutationCommitter.finish(
                    result,
                    stagedImagePaths: [],
                    deleteImage: { path in
                        Self.deleteManagedImage(path, in: store)
                    }
                )
                DispatchQueue.main.async {
                    self?.applyMutationCompletion(
                        result,
                        completion: completion,
                        actionName: actionName
                    )
                }
            }
        }
    }

    /// §4.8: delegates to the shared flow instead of duplicating the panel,
    /// the hint text, and the result alert from `AppDelegate`.
    @objc func importSnippets() {
        SnippetImportFlow.present(from: view.window) { [weak self] in
            self?.reloadGroups()
        }
    }

    @objc func importMacOSTextReplacements() {
        SnippetImportFlow.presentLiveMacOSTextReplacements(from: view.window) { [weak self] in
            self?.reloadGroups()
        }
    }

    /// §0.4: JSON / Espanso YAML / CSV export.
    @objc func exportSnippets() {
        LibraryExporter.present(from: view.window)
    }

    /// Header Secrets button — opens the dedicated Secrets window explicitly.
    @objc func openSecrets() {
        (NSApp.delegate as? AppDelegate)?.openSecretManager(nil)
    }

    /// Header gear — opens Preferences ▸ General without a trip to the menu bar.
    @objc func openSettings() {
        if let delegate = NSApp.delegate as? AppDelegate {
            delegate.openPreferences(nil, tab: .general)
        } else {
            PreferencesWindowController.shared.show(tab: .general, hotkeyManager: nil)
        }
    }

    /// §4.5: opens the dedicated Statistics pane (Preferences ▸ Statistics).
    @objc func openStatistics() {
        if let delegate = NSApp.delegate as? AppDelegate {
            delegate.openPreferences(nil, tab: .stats)
        } else {
            PreferencesWindowController.shared.show(tab: .stats, hotkeyManager: nil)
        }
    }

    // MARK: - Context menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === groupContextMenu {
            buildGroupContextMenu(menu)
        } else if menu === snippetContextMenu {
            buildSnippetContextMenu(menu)
        }
    }

    @objc private func publishSelectedGroupToSharedFolder() {
        guard let group = group(atOutlineRow: groupOutline.selectedRow), !group.isMounted else { return }
        let panel = NSOpenPanel()
        panel.title = loc.s("mount.publish.title")
        panel.message = loc.s("mount.publish.message", group.name)
        panel.prompt = loc.s("mount.publish.prompt")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let destination = panel.url else { return }
            guard let coordinator = self.library.mountCoordinator else { return }
            let result = coordinator.publishGroup(
                group,
                toDirectory: destination,
                primaryStore: self.library,
                removeFromPrimary: true
            )
            self.reloadGroups()
            if !result.success {
                DevTypeAlert.warn(
                    title: self.loc.s("mount.publish.title"),
                    message: result.message ?? self.loc.s("mount.publish.error.writeFailed", ""),
                    window: self.view.window
                )
            } else if result.omittedSecretCount > 0 {
                DevTypeAlert.warn(
                    title: self.loc.s("mount.publish.secretsOmitted.title"),
                    message: self.loc.s(
                        "mount.publish.secretsOmitted.message",
                        result.omittedSecretCount,
                        result.record?.displayName ?? group.name
                    ),
                    window: self.view.window
                )
            }
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    @objc private func unmountSelectedGroupFolder() {
        guard let group = group(atOutlineRow: groupOutline.selectedRow),
              let mountID = group.mountID,
              let coordinator = library.mountCoordinator else { return }
        do {
            try coordinator.unmount(id: mountID)
            reloadGroups(clampSelectionOnRemoval: true)
        } catch {
            DevTypeAlert.warn(
                title: loc.s("mount.unmount.title"),
                message: error.localizedDescription,
                window: view.window
            )
        }
    }

    @objc func exportSelectedGroup() {
        guard let group = group(atOutlineRow: groupOutline.selectedRow) else { return }
        let snippetIDs = exportableSnippetIDs(forGroupID: group.id)
        guard !snippetIDs.isEmpty else { return }
        LibraryExporter.present(from: view.window, store: library, restrictedTo: snippetIDs)
    }

    func exportableSnippetIDs(forGroupID groupID: UUID) -> Set<UUID> {
        Set(groupTree.snippets(inSubtreeOf: groupID).map(\.id))
    }

    @objc func duplicateSelectedGroup() {
        guard let group = group(atOutlineRow: groupOutline.selectedRow) else { return }
        duplicateGroup(group.id)
    }

    func duplicateGroup(
        _ sourceGroupID: UUID,
        completion: ((SnippetStore.GroupMutationResult?) -> Void)? = nil
    ) {
        let store = library
        let actionName = loc.s("manager.undo.duplicateGroup")
        let imageDuplicator = duplicateImageOverride
        let stagedImageDeleter = deleteStagedImageOverride
        store.mutationQueue.async { [weak self] in
            let preflightGroups = store.loadGroups()
            let preflightTree = SnippetGroupTree(groups: preflightGroups)
            let preflightSubtreeGroups = preflightTree.subtreeIDs(of: sourceGroupID)
                .compactMap { preflightTree.group(for: $0) }
            guard !preflightSubtreeGroups.isEmpty else {
                DispatchQueue.main.async {
                    self?.applyMutationCompletion(
                        .rejected(current: preflightGroups),
                        completion: .stale(cleanupFailures: 0),
                        actionName: actionName,
                        hadStagedImages: false
                    )
                    completion?(.rejected(current: preflightGroups))
                }
                return
            }

            var stagedBySnippetID: [UUID: (sourcePath: String, copiedPath: String)] = [:]
            var stagedImagePaths: [String] = []
            do {
                for sourceGroup in preflightSubtreeGroups {
                    for snippet in sourceGroup.snippets where snippet.isImageSnippet {
                        let sourceDir = snippet.mountOrigin?.imagesDirectory ?? sourceGroup.mountOrigin?.imagesDirectory
                        let copied = try Self.duplicateGroupImageAttachment(
                            snippet.imagePath,
                            sourceDirectory: sourceDir,
                            override: imageDuplicator
                        )
                        guard !copied.isEmpty else {
                            throw ImageAttachmentStore.StoreError.saveFailed(snippet.imagePath)
                        }
                        stagedBySnippetID[snippet.id] = (sourcePath: snippet.imagePath, copiedPath: copied)
                        stagedImagePaths.append(copied)
                    }
                }
            } catch {
                let cleanupFailures = stagedImagePaths.reduce(into: 0) { failures, path in
                    if !Self.deleteManagedImage(path, in: store, deleteFile: stagedImageDeleter) { failures += 1 }
                }
                DispatchQueue.main.async {
                    self?.presentFailedGroupDuplication(error, cleanupFailures: cleanupFailures)
                    completion?(nil)
                }
                return
            }

            var clonedRootID: UUID?
            let result = store.mutateGroups { latest in
                do {
                    guard let plan = try Self.cloneGroupSubtree(
                        rootID: sourceGroupID,
                        in: latest,
                        duplicateImage: { snippet, _ in
                            guard let staged = stagedBySnippetID[snippet.id],
                                  staged.sourcePath == snippet.imagePath else {
                                throw ImageAttachmentStore.StoreError.saveFailed(snippet.imagePath)
                            }
                            return staged.copiedPath
                        }
                    ) else {
                        return false
                    }
                    latest.append(contentsOf: plan.clonedGroups)
                    clonedRootID = plan.clonedRootID
                    return true
                } catch {
                    return false
                }
            }

            let cleanupOutcome = SnippetManagerMutationCommitter.finish(
                result,
                stagedImagePaths: stagedImagePaths,
                deleteImage: { path in
                    Self.deleteManagedImage(path, in: store, deleteFile: stagedImageDeleter)
                }
            )
            DispatchQueue.main.async {
                self?.applyMutationCompletion(
                    result,
                    completion: cleanupOutcome,
                    actionName: actionName,
                    hadStagedImages: !stagedImagePaths.isEmpty,
                    onCommit: {
                        if let clonedRootID {
                            self?.sidebarSelection = .group(clonedRootID)
                        }
                    }
                )
                completion?(result)
            }
        }
    }

    static func cloneGroupSubtree(
        rootID: UUID,
        in groups: [SnippetGroup],
        duplicateImage: (SnippetModel, SnippetGroup) throws -> String
    ) throws -> (clonedGroups: [SnippetGroup], clonedRootID: UUID)? {
        let tree = SnippetGroupTree(groups: groups)
        let subtreeIDs = tree.subtreeIDs(of: rootID)
        guard !subtreeIDs.isEmpty else { return nil }
        let subtreeGroups = subtreeIDs.compactMap { tree.group(for: $0) }
        guard subtreeGroups.count == subtreeIDs.count else { return nil }

        var idMap: [UUID: UUID] = [:]
        idMap.reserveCapacity(subtreeIDs.count)
        for oldID in subtreeIDs {
            idMap[oldID] = UUID()
        }
        guard let clonedRootID = idMap[rootID] else { return nil }

        let rootGroup = subtreeGroups[0]
        let rootSourceParentID = tree.effectiveParentID(for: rootID)
        let clonedRootParentID: UUID?
        if !rootGroup.isMounted,
           !rootGroup.isReadOnly,
           let parentID = rootSourceParentID,
           let parentGroup = tree.group(for: parentID),
           !parentGroup.isMounted,
           !parentGroup.isReadOnly {
            clonedRootParentID = parentID
        } else {
            clonedRootParentID = nil
        }

        var planner = SnippetDuplicationPlanner(existing: groups.flatMap(\.snippets))
        var occupiedNames = Set(groups.map { $0.name.lowercased() })
        var clonedGroups: [SnippetGroup] = []
        clonedGroups.reserveCapacity(subtreeGroups.count)

        for sourceGroup in subtreeGroups {
            guard let newGroupID = idMap[sourceGroup.id] else { continue }
            let newParentID: UUID?
            if sourceGroup.id == rootID {
                newParentID = clonedRootParentID
            } else {
                newParentID = tree.effectiveParentID(for: sourceGroup.id).flatMap { idMap[$0] }
            }
            let newName = uniqueDuplicateGroupName(basedOn: sourceGroup.name, occupiedNames: &occupiedNames)
            let clonedSnippets = try sourceGroup.snippets.map { snippet in
                try planner.duplicate(snippet) { _ in
                    try duplicateImage(snippet, sourceGroup)
                }
            }
            var cloned = SnippetGroup(
                id: newGroupID,
                name: newName,
                enabled: sourceGroup.enabled,
                symbol: sourceGroup.symbol,
                colorHex: sourceGroup.colorHex,
                includeApps: sourceGroup.includeApps,
                excludeApps: sourceGroup.excludeApps,
                includeWindowTitles: sourceGroup.includeWindowTitles,
                excludeWindowTitles: sourceGroup.excludeWindowTitles,
                includeWindowTitleRegexes: sourceGroup.includeWindowTitleRegexes,
                excludeWindowTitleRegexes: sourceGroup.excludeWindowTitleRegexes,
                includeURLs: sourceGroup.includeURLs,
                excludeURLs: sourceGroup.excludeURLs,
                includeExecPatterns: sourceGroup.includeExecPatterns,
                excludeExecPatterns: sourceGroup.excludeExecPatterns,
                expansionPolicy: sourceGroup.expansionPolicy,
                caseMode: sourceGroup.caseMode,
                snippets: clonedSnippets,
                parentID: newParentID,
                includeInQuickSearch: sourceGroup.includeInQuickSearch,
                triggerPrefix: sourceGroup.triggerPrefix,
                triggerSuffix: sourceGroup.triggerSuffix
            )
            cloned.mountOrigin = nil
            clonedGroups.append(cloned)
        }

        return (clonedGroups: clonedGroups, clonedRootID: clonedRootID)
    }

    private static func uniqueDuplicateGroupName(
        basedOn baseName: String,
        occupiedNames: inout Set<String>
    ) -> String {
        let stem = baseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Group" : baseName
        var attempt = 1
        var candidate = "\(stem) Copy"
        while occupiedNames.contains(candidate.lowercased()) {
            attempt += 1
            candidate = "\(stem) Copy \(attempt)"
        }
        occupiedNames.insert(candidate.lowercased())
        return candidate
    }

    private static func duplicateGroupImageAttachment(
        _ path: String,
        sourceDirectory: URL?,
        override: ((String) throws -> String)?,
        imageStore: ImageAttachmentStore = .shared
    ) throws -> String {
        if let override {
            return try override(path)
        }
        guard let sourceURL = imageStore.containedURL(forImagePath: path, in: sourceDirectory) else {
            throw ImageAttachmentStore.StoreError.unreadableImage(path)
        }
        return try imageStore.importImage(from: sourceURL)
    }

    private func presentFailedGroupDuplication(_ error: Error, cleanupFailures: Int) {
        DevTypeAlert.warn(
            title: loc.s("manager.group.duplicate"),
            message: error.localizedDescription,
            window: view.window
        )
        if cleanupFailures > 0 {
            DevTypeLog.app.error(
                "[Manager] attachment cleanup incomplete count=\(cleanupFailures, privacy: .public)"
            )
            DevTypeAlert.warn(
                title: loc.s("manager.resources.cleanupFailed.title"),
                message: loc.s("manager.resources.cleanupFailed.message", cleanupFailures),
                window: view.window
            )
        }
        reloadGroups()
    }

    private func buildGroupContextMenu(_ menu: NSMenu) {
        let row = groupOutline.clickedRow >= 0 ? groupOutline.clickedRow : groupOutline.selectedRow
        guard let group = group(atOutlineRow: row) else { return }
        if groupOutline.selectedRow != row {
            groupOutline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }

        let hasSnippets = groupTree.totalSnippetCount(inSubtreeOf: group.id) > 0
        let duplicateGroup = NSMenuItem(
            title: loc.s(group.isMounted ? "manager.group.duplicateToLocal" : "manager.group.duplicate"),
            action: #selector(duplicateSelectedGroup),
            keyEquivalent: "d"
        )
        duplicateGroup.keyEquivalentModifierMask = [.command]
        duplicateGroup.target = self
        duplicateGroup.image = DevTypeTheme.menuIcon("plus.square.on.square")

        let exportGroup = NSMenuItem(
            title: loc.s("manager.group.export"),
            action: #selector(exportSelectedGroup),
            keyEquivalent: ""
        )
        exportGroup.target = self
        exportGroup.image = DevTypeTheme.menuIcon("square.and.arrow.up")
        exportGroup.isEnabled = hasSnippets

        if group.isReadOnly {
            let badge = NSMenuItem(
                title: loc.s("mount.menu.readOnlyBadge", group.mountDisplayName ?? group.name),
                action: nil,
                keyEquivalent: ""
            )
            badge.isEnabled = false
            badge.image = DevTypeTheme.menuIcon("lock.fill")

            let unmount = NSMenuItem(
                title: loc.s("mount.action.unmount"),
                action: #selector(unmountSelectedGroupFolder),
                keyEquivalent: ""
            )
            unmount.target = self
            unmount.image = DevTypeTheme.menuIcon("eject")

            menu.items = [badge, .separator(), duplicateGroup, exportGroup, .separator(), unmount]
            return
        }

        // §5.4: every item used to carry `keyEquivalent: ""`, so these were
        // right-click only. The equivalents shown here double as discoverability
        // for the `keyDown` handlers below.
        let edit = NSMenuItem(title: loc.s("manager.group.edit"), action: #selector(editSelectedGroup), keyEquivalent: "\r")
        edit.keyEquivalentModifierMask = []
        edit.target = self
        edit.image = DevTypeTheme.menuIcon("pencil")

        let toggle = NSMenuItem(
            title: group.enabled ? loc.s("manager.group.disable") : loc.s("manager.group.enable"),
            action: #selector(toggleSelectedGroup),
            keyEquivalent: " "
        )
        toggle.keyEquivalentModifierMask = []
        toggle.target = self
        toggle.image = DevTypeTheme.menuIcon(group.enabled ? "pause.circle" : "play.circle")

        var items: [NSMenuItem] = [edit, toggle]
        if !group.isMounted, groupTree.canAddChild(to: group.id) {
            let addSub = NSMenuItem(
                title: loc.s("manager.group.addSubgroup"),
                action: #selector(addSubgroup),
                keyEquivalent: "n"
            )
            addSub.keyEquivalentModifierMask = [.shift, .command]
            addSub.target = self
            addSub.image = DevTypeTheme.menuIcon("folder.badge.plus")
            items.append(addSub)
        }
        items.append(duplicateGroup)

        let upKey = UnicodeScalar(NSUpArrowFunctionKey).map(String.init) ?? ""
        let downKey = UnicodeScalar(NSDownArrowFunctionKey).map(String.init) ?? ""

        let moveUp = NSMenuItem(
            title: loc.s("manager.moveUp"),
            action: #selector(moveSelectedGroupUp),
            keyEquivalent: upKey
        )
        moveUp.keyEquivalentModifierMask = [.option, .command]
        moveUp.target = self
        moveUp.image = DevTypeTheme.menuIcon("arrow.up")
        moveUp.isEnabled = !group.isMounted && canMoveGroup(group.id, direction: .up)

        let moveDown = NSMenuItem(
            title: loc.s("manager.moveDown"),
            action: #selector(moveSelectedGroupDown),
            keyEquivalent: downKey
        )
        moveDown.keyEquivalentModifierMask = [.option, .command]
        moveDown.target = self
        moveDown.image = DevTypeTheme.menuIcon("arrow.down")
        moveDown.isEnabled = !group.isMounted && canMoveGroup(group.id, direction: .down)

        items.append(.separator())
        items.append(moveUp)
        items.append(moveDown)

        if !group.isMounted, let parentSubmenu = buildMoveGroupToParentMenu(for: group.id) {
            let moveToParent = NSMenuItem(
                title: loc.s("manager.group.moveToParent"),
                action: nil,
                keyEquivalent: "m"
            )
            moveToParent.keyEquivalentModifierMask = [.control, .command]
            moveToParent.image = DevTypeTheme.menuIcon("folder")
            moveToParent.submenu = parentSubmenu
            items.append(moveToParent)
        }

        items.append(.separator())
        items.append(exportGroup)

        if group.isMounted {
            let unmount = NSMenuItem(
                title: loc.s("mount.action.unmount"),
                action: #selector(unmountSelectedGroupFolder),
                keyEquivalent: ""
            )
            unmount.target = self
            unmount.image = DevTypeTheme.menuIcon("eject")
            items.append(unmount)
        } else {
            let publish = NSMenuItem(
                title: loc.s("mount.action.publishGroup"),
                action: #selector(publishSelectedGroupToSharedFolder),
                keyEquivalent: ""
            )
            publish.target = self
            publish.image = DevTypeTheme.menuIcon("folder.badge.person.crop")
            items.append(publish)
        }

        let delete = NSMenuItem(
            title: loc.s("manager.group.delete"),
            action: #selector(deleteSelectedGroup),
            keyEquivalent: "\u{8}"
        )
        delete.keyEquivalentModifierMask = []
        delete.target = self
        delete.image = DevTypeTheme.menuIcon("trash")

        items.append(.separator())
        items.append(delete)
        menu.items = items
    }

    func buildMoveGroupToParentMenu(for groupID: UUID) -> NSMenu? {
        guard groupTree.group(for: groupID) != nil else { return nil }
        let currentParentID = groupTree.effectiveParentID(for: groupID)
        let menu = NSMenu()
        menu.autoenablesItems = false

        let canPromote = currentParentID != nil && groupTree.canReparent(groupID: groupID, toParent: nil)
        let candidateTargets = groupTree.flattenedGroupsWithDepth().filter { entry in
            entry.group.id != currentParentID
                && groupTree.canReparent(groupID: groupID, toParent: entry.group.id)
        }

        if canPromote {
            let topLevel = NSMenuItem(
                title: loc.s("manager.group.topLevel"),
                action: #selector(moveSelectedGroupToParent(_:)),
                keyEquivalent: ""
            )
            topLevel.target = self
            topLevel.representedObject = GroupReparentMenuTarget(groupID: groupID, parentID: nil)
            topLevel.image = DevTypeTheme.menuIcon("arrow.up.to.line")
            menu.addItem(topLevel)
            if !candidateTargets.isEmpty {
                menu.addItem(.separator())
            }
        }

        for entry in candidateTargets {
            let prefix = entry.depth > 1 ? String(repeating: "  ", count: entry.depth - 1) + "↳ " : ""
            let item = NSMenuItem(
                title: prefix + entry.group.name,
                action: #selector(moveSelectedGroupToParent(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = GroupReparentMenuTarget(groupID: groupID, parentID: entry.group.id)
            item.image = DevTypeTheme.menuIcon(entry.group.symbol)
            menu.addItem(item)
        }

        return menu.items.isEmpty ? nil : menu
    }

    @discardableResult
    func presentMoveGroupToParentMenuForSelection() -> Bool {
        let row = groupOutline.selectedRow
        guard let group = group(atOutlineRow: row),
              let menu = buildMoveGroupToParentMenu(for: group.id) else { return false }
        let rowRect = groupOutline.rect(ofRow: row)
        let anchorPoint = NSPoint(x: max(12, rowRect.minX + 12), y: rowRect.maxY)
        if let override = presentMoveGroupToParentMenuOverrideForTesting {
            override(menu, anchorPoint, groupOutline)
            return true
        }
        menu.popUp(positioning: nil, at: anchorPoint, in: groupOutline)
        return true
    }

    @objc private func moveSelectedGroupUp() {
        _ = moveSelectedGroup(direction: .up)
    }

    @objc private func moveSelectedGroupDown() {
        _ = moveSelectedGroup(direction: .down)
    }

    @objc private func moveSelectedGroupToParent(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? GroupReparentMenuTarget else { return }
        _ = moveGroup(target.groupID, toParent: target.parentID, preserveOutlineFocus: true)
    }

    @objc private func moveSelectedSnippetsUp() {
        _ = moveSelectedSnippets(direction: .up)
    }

    @objc private func moveSelectedSnippetsDown() {
        _ = moveSelectedSnippets(direction: .down)
    }

    // MARK: - §5.4 Keyboard handling

    /// Delete removes, Return edits, ⌘D duplicates, ⌃⌘M moves to group, ⌥⌘↑/↓ reorders, Space toggles enabled.
    /// Returns true when the event was consumed.
    func handleSnippetKeyDown(_ event: NSEvent) -> Bool {
        let hasSelection = tableView.selectedRow >= 0 && tableView.selectedRow < snippets.count

        if KeyboardNavigation.isSelectAllShortcut(event) {
            selectAllSnippets()
            return true
        }
        if KeyboardNavigation.isMoveToGroupShortcut(event) {
            return presentMoveToGroupMenuForSelection()
        }
        if KeyboardNavigation.isMoveUpShortcut(event) {
            return moveSelectedSnippets(direction: .up)
        }
        if KeyboardNavigation.isMoveDownShortcut(event) {
            return moveSelectedSnippets(direction: .down)
        }
        if KeyboardNavigation.isDuplicateShortcut(event) {
            guard hasSelection else { return true }
            if tableView.selectedRowIndexes.count > 1 {
                bulkDuplicateSelected()
            } else {
                duplicateSelectedSnippet()
            }
            return true
        }
        if KeyboardNavigation.isDeleteKey(event) {
            guard hasSelection else { return true }
            if tableView.selectedRowIndexes.count > 1 {
                bulkDeleteSelected()
            } else {
                deleteSnippet()
            }
            return true
        }
        if KeyboardNavigation.isConfirmKey(event) {
            guard hasSelection else { return true }
            editSelectedSnippet()
            return true
        }
        if KeyboardNavigation.isSpaceKey(event) {
            guard hasSelection else { return true }
            if tableView.selectedRowIndexes.count > 1 {
                let anyDisabled = tableView.selectedRowIndexes.contains { $0 < snippets.count && !snippets[$0].enabled }
                if anyDisabled { bulkEnableSelected() } else { bulkDisableSelected() }
            } else {
                toggleSelectedSnippetEnabled()
            }
            return true
        }
        return false
    }

    /// ⇧⌘N adds a subgroup, ⌘D duplicates, ⌃⌘M moves to parent, ⌥⌘↑/↓ reorders siblings, Return edits, Delete removes, Space toggles.
    func handleGroupKeyDown(_ event: NSEvent) -> Bool {
        if KeyboardNavigation.isAddSubgroupShortcut(event) {
            return performAddSubgroupCommand()
        }
        if KeyboardNavigation.isDuplicateShortcut(event) {
            guard group(atOutlineRow: groupOutline.selectedRow) != nil else { return false }
            duplicateSelectedGroup()
            return true
        }
        if KeyboardNavigation.isMoveToGroupShortcut(event) {
            return presentMoveGroupToParentMenuForSelection()
        }
        if KeyboardNavigation.isMoveUpShortcut(event) {
            return moveSelectedGroup(direction: .up)
        }
        if KeyboardNavigation.isMoveDownShortcut(event) {
            return moveSelectedGroup(direction: .down)
        }
        guard KeyboardNavigation.hasNoChordModifiers(event) else { return false }
        guard group(atOutlineRow: groupOutline.selectedRow) != nil else { return false }
        if KeyboardNavigation.isDeleteKey(event) {
            deleteSelectedGroup()
            return true
        }
        if KeyboardNavigation.isConfirmKey(event) {
            editSelectedGroup()
            return true
        }
        if KeyboardNavigation.isSpaceKey(event) {
            toggleSelectedGroup()
            return true
        }
        return false
    }

    /// Keyboard equivalent of clicking the row's enable switch.
    @objc private func toggleSelectedSnippetEnabled() {
        let row = tableView.selectedRow
        guard row >= 0, row < snippets.count else { return }
        let id = snippets[row].id
        mutate(loc.s("manager.undo.toggle")) { groups in
            for gi in groups.indices {
                if let si = groups[gi].snippets.firstIndex(where: { $0.id == id }) {
                    groups[gi].snippets[si].enabled.toggle()
                    break
                }
            }
        }
    }

    @objc private func toggleSelectedSnippetPinned() {
        let row = tableView.selectedRow
        guard row >= 0, row < snippets.count else { return }
        let id = snippets[row].id
        let nextPinned = !snippets[row].isPinned
        mutate(loc.s(nextPinned ? "manager.undo.pin" : "manager.undo.unpin")) { groups in
            for gi in groups.indices {
                if let si = groups[gi].snippets.firstIndex(where: { $0.id == id }) {
                    groups[gi].snippets[si].isPinned = nextPinned
                    break
                }
            }
        }
    }

    func buildMoveToGroupMenu(for selectedRows: IndexSet) -> NSMenu? {
        let validRows = selectedRows.filter { $0 >= 0 && $0 < snippets.count }
        guard !validRows.isEmpty else { return nil }
        let isMultiSelection = validRows.count > 1
        let currentGroupID: UUID? = isMultiSelection
            ? nil
            : groupIndex(for: snippets[validRows[0]].id).map { groups[$0.0].id }
        let destinations = groupTree.flattenedGroupsWithDepth().filter {
            $0.group.id != currentGroupID && !$0.group.isReadOnly
        }
        guard !destinations.isEmpty else { return nil }

        let menu = NSMenu()
        for entry in destinations {
            let prefix = entry.depth > 1 ? String(repeating: "  ", count: entry.depth - 1) + "↳ " : ""
            let item: NSMenuItem
            if isMultiSelection {
                item = NSMenuItem(
                    title: prefix + entry.group.name,
                    action: #selector(confirmBulkMove(_:)),
                    keyEquivalent: ""
                )
                item.representedObject = entry.group.id
            } else {
                item = NSMenuItem(
                    title: prefix + entry.group.name,
                    action: #selector(moveSelectedSnippetToGroup(_:)),
                    keyEquivalent: ""
                )
                item.representedObject = entry.group.id.uuidString
            }
            item.target = self
            item.image = DevTypeTheme.menuIcon(entry.group.symbol)
            menu.addItem(item)
        }
        return menu
    }

    @discardableResult
    func presentMoveToGroupMenuForSelection() -> Bool {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard let menu = buildMoveToGroupMenu(for: selectedRows),
              let anchorRow = selectedRows.first else { return false }
        let rowRect = tableView.rect(ofRow: anchorRow)
        let anchorPoint = NSPoint(x: max(12, rowRect.minX + 12), y: rowRect.maxY)
        if let override = presentMoveToGroupMenuOverrideForTesting {
            override(menu, anchorPoint, tableView)
            return true
        }
        menu.popUp(positioning: nil, at: anchorPoint, in: tableView)
        return true
    }

    @objc func listenToSelectedSnippet() {
        let row = tableView.selectedRow
        guard row >= 0, row < snippets.count else { return }
        let snippet = snippets[row]
        guard !snippet.isSecret, !snippet.isImageSnippet, !snippet.isAITransformSnippet else { return }
        if !inspectorCard.isHidden, inspectorController.inspectedSnippetID == snippet.id {
            _ = inspectorController.startSpeechPlaybackIfEligible()
        } else {
            _ = VoiceSpeechController.shared.startPlayback(snippet: snippet)
        }
    }

    private func buildSnippetContextMenu(_ menu: NSMenu) {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard row >= 0, row < snippets.count else { return }
        if !tableView.selectedRowIndexes.contains(row) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        let selectedRows = IndexSet(tableView.selectedRowIndexes.filter { $0 >= 0 && $0 < snippets.count })
        guard !selectedRows.isEmpty else { return }
        let isMultiSelection = selectedRows.count > 1

        var items: [NSMenuItem] = []
        let delete: NSMenuItem

        if isMultiSelection {
            let selectedSnippets = selectedRows.map { snippets[$0] }
            let hasWritable = selectedSnippets.contains { !$0.isReadOnly }
            let hasUnpinned = selectedSnippets.contains { !$0.isPinned }
            let hasPinned = selectedSnippets.contains { $0.isPinned }

            if hasUnpinned {
                let pin = NSMenuItem(
                    title: loc.s("manager.bulk.pin"),
                    action: #selector(bulkPinSelected),
                    keyEquivalent: ""
                )
                pin.target = self
                pin.image = DevTypeTheme.menuIcon("pin")
                pin.isEnabled = hasWritable
                items.append(pin)
            }
            if hasPinned {
                let unpin = NSMenuItem(
                    title: loc.s("manager.bulk.unpin"),
                    action: #selector(bulkUnpinSelected),
                    keyEquivalent: ""
                )
                unpin.target = self
                unpin.image = DevTypeTheme.menuIcon("pin.slash")
                unpin.isEnabled = hasWritable
                items.append(unpin)
            }

            let duplicate = NSMenuItem(
                title: loc.s("manager.bulk.duplicate"),
                action: #selector(bulkDuplicateSelected),
                keyEquivalent: "d"
            )
            duplicate.keyEquivalentModifierMask = [.command]
            duplicate.target = self
            duplicate.image = DevTypeTheme.menuIcon("plus.square.on.square")
            duplicate.isEnabled = hasWritable
            items.append(duplicate)

            delete = NSMenuItem(
                title: loc.s("manager.bulk.delete"),
                action: #selector(bulkDeleteSelected),
                keyEquivalent: "\u{8}"
            )
            delete.keyEquivalentModifierMask = []
            delete.target = self
            delete.image = DevTypeTheme.menuIcon("trash")
            delete.isEnabled = hasWritable
        } else {
            let snippet = snippets[row]
            let isReadOnly = snippet.isReadOnly

            // §5.4: real key equivalents. Delete deletes, Return edits, ⌘D duplicates
            // — all also handled directly in `handleSnippetKeyDown`.
            let edit = NSMenuItem(title: loc.s("manager.edit"), action: #selector(editSelectedSnippet), keyEquivalent: "\r")
            edit.keyEquivalentModifierMask = []
            edit.target = self
            edit.image = DevTypeTheme.menuIcon("pencil")
            edit.isEnabled = !isReadOnly

            let pin = NSMenuItem(
                title: loc.s(snippet.isPinned ? "manager.snippet.unpin" : "manager.snippet.pin"),
                action: #selector(toggleSelectedSnippetPinned),
                keyEquivalent: ""
            )
            pin.target = self
            pin.image = DevTypeTheme.menuIcon(snippet.isPinned ? "pin.slash" : "pin")
            pin.isEnabled = !isReadOnly

            let duplicate = NSMenuItem(
                title: loc.s("manager.duplicate"),
                action: #selector(duplicateSelectedSnippet),
                keyEquivalent: "d"
            )
            duplicate.keyEquivalentModifierMask = [.command]
            duplicate.target = self
            duplicate.image = DevTypeTheme.menuIcon("plus.square.on.square")
            duplicate.isEnabled = !isReadOnly

            delete = NSMenuItem(
                title: loc.s("manager.delete"),
                action: #selector(deleteSnippet),
                keyEquivalent: "\u{8}"
            )
            delete.keyEquivalentModifierMask = []
            delete.target = self
            delete.image = DevTypeTheme.menuIcon("trash")
            delete.isEnabled = !isReadOnly

            items.append(edit)
            if VoiceSpeechController.shared.isSpeechSynthesisEnabled,
               !snippet.isSecret,
               !snippet.isImageSnippet,
               !snippet.isAITransformSnippet {
                let listen = NSMenuItem(
                    title: loc.s("manager.snippet.listen"),
                    action: #selector(listenToSelectedSnippet),
                    keyEquivalent: ""
                )
                listen.target = self
                listen.image = DevTypeTheme.menuIcon("speaker.wave.2")
                items.append(listen)
            }
            items.append(contentsOf: [pin, duplicate])
        }

        // "Move to Group" submenu listing every other group in tree order.
        if let submenu = buildMoveToGroupMenu(for: selectedRows) {
            let move = NSMenuItem(title: loc.s("manager.moveToGroup"), action: nil, keyEquivalent: "m")
            move.keyEquivalentModifierMask = [.control, .command]
            move.image = DevTypeTheme.menuIcon("folder")
            move.submenu = submenu
            items.append(move)
        }

        if canReorderSnippets {
            let upKey = UnicodeScalar(NSUpArrowFunctionKey).map(String.init) ?? ""
            let downKey = UnicodeScalar(NSDownArrowFunctionKey).map(String.init) ?? ""

            let moveUp = NSMenuItem(
                title: loc.s("manager.moveUp"),
                action: #selector(moveSelectedSnippetsUp),
                keyEquivalent: upKey
            )
            moveUp.keyEquivalentModifierMask = [.option, .command]
            moveUp.target = self
            moveUp.image = DevTypeTheme.menuIcon("arrow.up")
            moveUp.isEnabled = canMoveSnippets(at: selectedRows, direction: .up)

            let moveDown = NSMenuItem(
                title: loc.s("manager.moveDown"),
                action: #selector(moveSelectedSnippetsDown),
                keyEquivalent: downKey
            )
            moveDown.keyEquivalentModifierMask = [.option, .command]
            moveDown.target = self
            moveDown.image = DevTypeTheme.menuIcon("arrow.down")
            moveDown.isEnabled = canMoveSnippets(at: selectedRows, direction: .down)

            items.append(.separator())
            items.append(moveUp)
            items.append(moveDown)
        }

        items.append(.separator())
        items.append(delete)
        menu.items = items
    }
}
