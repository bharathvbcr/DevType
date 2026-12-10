import AppKit
import ExpanderEngine

extension SnippetManagerViewController {
    var isConflictResolutionMode: Bool {
        activeFilter == .conflicts
    }

    func snippet(atTableRow row: Int) -> SnippetModel? {
        if isConflictResolutionMode {
            guard conflictRows.indices.contains(row) else { return nil }
            return conflictRows[row].snippet
        }
        guard snippets.indices.contains(row) else { return nil }
        return snippets[row]
    }

    func selectedSnippetsForAction() -> [SnippetModel] {
        var seen = Set<UUID>()
        var result: [SnippetModel] = []
        for row in tableView.selectedRowIndexes {
            guard let snippet = snippet(atTableRow: row) else { continue }
            if seen.insert(snippet.id).inserted {
                result.append(snippet)
            }
        }
        return result
    }

    func rowIndexes(forSnippetIDs ids: Set<UUID>) -> IndexSet {
        guard !ids.isEmpty else { return IndexSet() }
        if isConflictResolutionMode {
            return IndexSet(conflictRows.indices.filter { index in
                guard let snippet = conflictRows[index].snippet else { return false }
                return ids.contains(snippet.id)
            })
        }
        return IndexSet(snippets.indices.filter { ids.contains(snippets[$0].id) })
    }

    /// Builds or returns the revision-cached `ConflictResolverSnapshot` for the current library.
    func currentConflictSnapshot() -> ConflictResolverSnapshot {
        let revision = library.libraryRevision
        let detectionEnabled = SnippetStore.isConflictDetectionEnabled
        if groupsRevision == revision,
           let cached = cachedConflictSnapshot,
           cachedConflictRevision == revision,
           cachedConflictDetectionEnabled == detectionEnabled {
            return cached
        }

        let detected: [SnippetStore.TriggerConflict]?
        if groupsRevision == revision {
            detected = TriggerConflictsCache.shared.conflicts(
                in: library,
                detectionEnabled: detectionEnabled
            )
        } else {
            detected = nil
        }

        let snapshot = ConflictResolverSnapshot(
            groups: groups,
            detectionEnabled: detectionEnabled,
            conflicts: detected
        )

        if groupsRevision == revision {
            cachedConflictSnapshot = snapshot
            cachedConflictIDs = Set(snapshot.rows.flatMap { $0.conflict.snippetIDs })
            cachedConflictRevision = revision
            cachedConflictDetectionEnabled = detectionEnabled
        }
        return snapshot
    }

    func resolveConflict(
        target: SnippetStore.TriggerConflictTarget,
        action: SnippetStore.TriggerConflictResolutionAction
    ) {
        switch library.resolveTriggerConflict(target: target, action: action) {
        case .persisted:
            reloadGroups()
        case .targetUnavailable:
            reloadGroups()
            DevTypeAlert.warn(
                title: loc.s("conflict.resolver.stale.title"),
                message: loc.s("conflict.resolver.stale.message"),
                window: view.window
            )
        case .refused(let outcome):
            reloadGroups()
            LibraryHealthMonitor.shared.refresh()
            DevTypeAlert.warn(
                title: loc.s("library.save.title"),
                message: conflictSaveFailureMessage(for: outcome),
                window: view.window
            )
        }
    }

    func editConflictItem(_ item: ConflictResolverSnapshot.Item) {
        presentEditor(for: item.snippet, draft: nil)
    }

    func confirmDeleteConflictItem(_ item: ConflictResolverSnapshot.Item) {
        DevTypeAlert.confirm(
            title: loc.s("manager.delete.confirm.title"),
            message: loc.s("manager.delete.confirm.message", conflictSnippetTitle(item.snippet, loc: loc)),
            confirmTitle: loc.s("common.delete"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            self?.resolveConflict(target: item.target, action: .delete)
        }
    }

    func restoreConflictScrollAndFocus(
        previousOrigin: NSPoint,
        preservedEdit: ActiveInlineConflictEdit?
    ) {
        let clipView = scrollView.contentView
        let docHeight = scrollView.documentView?.bounds.height ?? 0
        let maxY = max(0, docHeight - clipView.bounds.height)
        let clampedOrigin = NSPoint(
            x: previousOrigin.x,
            y: min(max(0, previousOrigin.y), maxY)
        )
        clipView.scroll(to: clampedOrigin)
        scrollView.reflectScrolledClipView(clipView)

        guard let preservedEdit else { return }
        guard let rowIndex = conflictRows.firstIndex(where: {
            $0.item?.targetKey == preservedEdit.targetKey
        }) else {
            activeInlineConflictEdit = nil
            return
        }
        if let rowView = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: true)
            as? ConflictSnippetItemRowView {
            rowView.focusTriggerField(
                draftText: preservedEdit.draftText,
                selectedRange: preservedEdit.selectedRange
            )
        }
    }

    private func conflictSaveFailureMessage(for outcome: SnippetStore.SaveOutcome) -> String {
        switch outcome {
        case .saved, .savedWithoutBackup:
            return loc.s("library.save.banner")
        case .blockedByNewerSchema:
            return loc.s("library.save.blockedSchema")
        case .blockedByRemoteChange:
            return loc.s("library.save.blockedRemote")
        case .failed(let reason):
            return loc.s("library.save.failed", reason)
        }
    }
}
