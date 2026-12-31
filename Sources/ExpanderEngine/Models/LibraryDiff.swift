import Foundation

/// Structured snippet-level and group-level diff between two library snapshots.
///
/// Used by `LibraryDiffReviewSheet` for both sync-conflict resolution and backup-snapshot
/// restore previews. Secret values are never accessed or stored here; secret snippets
/// always render with `SnippetModel.maskedReplacement`.
public struct LibraryDiff: Equatable {
    public enum ChangeKind: String, Equatable, CaseIterable {
        case added
        case modified
        case removed
    }

    public struct SnippetChange: Equatable {
        public let snippetID: UUID
        public let groupName: String
        public let snippetTitle: String
        public let triggerKeyword: String
        public let kind: ChangeKind
        public let beforeSummary: String?
        public let afterSummary: String?
        public let isSecret: Bool

        public init(
            snippetID: UUID,
            groupName: String,
            snippetTitle: String,
            triggerKeyword: String,
            kind: ChangeKind,
            beforeSummary: String?,
            afterSummary: String?,
            isSecret: Bool
        ) {
            self.snippetID = snippetID
            self.groupName = groupName
            self.snippetTitle = snippetTitle
            self.triggerKeyword = triggerKeyword
            self.kind = kind
            self.beforeSummary = beforeSummary
            self.afterSummary = afterSummary
            self.isSecret = isSecret
        }
    }

    public struct GroupDiff: Equatable {
        public let groupName: String
        public let changes: [SnippetChange]

        public var addedCount: Int { changes.filter { $0.kind == .added }.count }
        public var modifiedCount: Int { changes.filter { $0.kind == .modified }.count }
        public var removedCount: Int { changes.filter { $0.kind == .removed }.count }

        public init(groupName: String, changes: [SnippetChange]) {
            self.groupName = groupName
            self.changes = changes
        }
    }

    public let groups: [GroupDiff]

    public var allChanges: [SnippetChange] { groups.flatMap(\.changes) }
    public var addedCount: Int { allChanges.filter { $0.kind == .added }.count }
    public var modifiedCount: Int { allChanges.filter { $0.kind == .modified }.count }
    public var removedCount: Int { allChanges.filter { $0.kind == .removed }.count }
    public var totalChangeCount: Int { allChanges.count }
    public var isEmpty: Bool { groups.isEmpty }

    public init(groups: [GroupDiff]) {
        self.groups = groups
    }

    /// Computes a deterministic per-group, per-snippet diff from `baseline` (current library)
    /// to `candidate` (remote conflict version or backup snapshot to restore).
    public static func compute(from baseline: [SnippetGroup], to candidate: [SnippetGroup]) -> LibraryDiff {
        var baseByID: [UUID: (groupName: String, snippet: SnippetModel)] = [:]
        for group in baseline {
            for snippet in group.snippets where baseByID[snippet.id] == nil {
                baseByID[snippet.id] = (group.name, snippet)
            }
        }

        var candByID: [UUID: (groupName: String, snippet: SnippetModel)] = [:]
        var orderedGroupNames: [String] = []
        var seenGroups = Set<String>()
        for group in candidate {
            if seenGroups.insert(group.name).inserted {
                orderedGroupNames.append(group.name)
            }
            for snippet in group.snippets where candByID[snippet.id] == nil {
                candByID[snippet.id] = (group.name, snippet)
            }
        }
        for group in baseline where seenGroups.insert(group.name).inserted {
            orderedGroupNames.append(group.name)
        }

        var changesByGroup: [String: [SnippetChange]] = [:]

        // Added and modified snippets (in candidate order)
        for group in candidate {
            for snippet in group.snippets {
                if let existing = baseByID[snippet.id] {
                    let groupChanged = existing.groupName != group.name
                    if groupChanged || existing.snippet != snippet {
                        let change = SnippetChange(
                            snippetID: snippet.id,
                            groupName: group.name,
                            snippetTitle: displayTitle(for: snippet),
                            triggerKeyword: snippet.triggerKeyword,
                            kind: .modified,
                            beforeSummary: summary(for: existing.snippet),
                            afterSummary: summary(for: snippet),
                            isSecret: snippet.isSecret
                        )
                        changesByGroup[group.name, default: []].append(change)
                    }
                } else {
                    let change = SnippetChange(
                        snippetID: snippet.id,
                        groupName: group.name,
                        snippetTitle: displayTitle(for: snippet),
                        triggerKeyword: snippet.triggerKeyword,
                        kind: .added,
                        beforeSummary: nil,
                        afterSummary: summary(for: snippet),
                        isSecret: snippet.isSecret
                    )
                    changesByGroup[group.name, default: []].append(change)
                }
            }
        }

        // Removed snippets (present in baseline, absent in candidate)
        for group in baseline {
            for snippet in group.snippets where candByID[snippet.id] == nil {
                let change = SnippetChange(
                    snippetID: snippet.id,
                    groupName: group.name,
                    snippetTitle: displayTitle(for: snippet),
                    triggerKeyword: snippet.triggerKeyword,
                    kind: .removed,
                    beforeSummary: summary(for: snippet),
                    afterSummary: nil,
                    isSecret: snippet.isSecret
                )
                changesByGroup[group.name, default: []].append(change)
            }
        }

        let groupDiffs: [GroupDiff] = orderedGroupNames.compactMap { name in
            guard let changes = changesByGroup[name], !changes.isEmpty else { return nil }
            return GroupDiff(groupName: name, changes: changes)
        }
        return LibraryDiff(groups: groupDiffs)
    }

    /// Snippet-level 2-way merge between `local` and `remote` documents.
    ///
    /// Unions groups by ID (falling back to name) and snippets globally by ID across all groups.
    /// When the same snippet ID appears in both documents — even in different groups after a
    /// move — the copy with the newer `updatedAt` timestamp wins in its group (local breaks ties)
    /// and the older copy is removed from its prior group. Secrets metadata is unioned by ID in
    /// the same way.
    public static func merge(local: SnippetDocument, remote: SnippetDocument) -> SnippetDocument {
        var mergedGroups = local.groups
        var snippetGroupIndex: [UUID: Int] = [:]
        for (groupIdx, group) in mergedGroups.enumerated() {
            for snippet in group.snippets where snippetGroupIndex[snippet.id] == nil {
                snippetGroupIndex[snippet.id] = groupIdx
            }
        }

        for remoteGroup in remote.groups {
            let targetGroupIndex: Int
            if let matchIndex = mergedGroups.firstIndex(where: { $0.id == remoteGroup.id })
                ?? mergedGroups.firstIndex(where: { $0.name == remoteGroup.name }) {
                targetGroupIndex = matchIndex
            } else {
                var newGroup = remoteGroup
                newGroup.snippets = []
                mergedGroups.append(newGroup)
                targetGroupIndex = mergedGroups.count - 1
            }

            for remoteSnippet in remoteGroup.snippets {
                if let existingGroupIdx = snippetGroupIndex[remoteSnippet.id],
                   let existingSnippetIdx = mergedGroups[existingGroupIdx].snippets
                       .firstIndex(where: { $0.id == remoteSnippet.id }) {
                    let existingSnippet = mergedGroups[existingGroupIdx].snippets[existingSnippetIdx]
                    if remoteSnippet.updatedAt > existingSnippet.updatedAt {
                        if existingGroupIdx == targetGroupIndex {
                            mergedGroups[existingGroupIdx].snippets[existingSnippetIdx] = remoteSnippet
                        } else {
                            mergedGroups[existingGroupIdx].snippets.remove(at: existingSnippetIdx)
                            mergedGroups[targetGroupIndex].snippets.append(remoteSnippet)
                            snippetGroupIndex[remoteSnippet.id] = targetGroupIndex
                        }
                    }
                } else {
                    mergedGroups[targetGroupIndex].snippets.append(remoteSnippet)
                    snippetGroupIndex[remoteSnippet.id] = targetGroupIndex
                }
            }
        }

        var mergedSecrets = local.secrets
        for remoteSecret in remote.secrets {
            if let idx = mergedSecrets.firstIndex(where: { $0.id == remoteSecret.id }) {
                if remoteSecret.updatedAt > mergedSecrets[idx].updatedAt {
                    mergedSecrets[idx] = remoteSecret
                }
            } else {
                mergedSecrets.append(remoteSecret)
            }
        }

        return SnippetDocument(
            schemaVersion: max(local.schemaVersion, remote.schemaVersion, SnippetDocument.currentSchemaVersion),
            groups: mergedGroups,
            secrets: mergedSecrets
        )
    }

    /// Applies only the selected snippet changes from `backup` onto `current`.
    ///
    /// Selected snippets present in `backup` are restored into the matching group in `current`
    /// (matched by group ID, falling back to group name, or created if absent). If a selected
    /// snippet currently resides in a different group, it is moved back to its backup group.
    /// Selected snippet IDs absent from `backup` (`.removed` changes) are removed from `current`.
    /// Unselected snippets and groups in `current` remain untouched.
    public static func applySelectedChanges(
        from backup: [SnippetGroup],
        onto current: [SnippetGroup],
        selectedSnippetIDs: Set<UUID>
    ) -> [SnippetGroup] {
        guard !selectedSnippetIDs.isEmpty else { return current }

        var result = current
        var currentGroupIndexBySnippetID: [UUID: Int] = [:]
        for (groupIdx, group) in result.enumerated() {
            for snippet in group.snippets where currentGroupIndexBySnippetID[snippet.id] == nil {
                currentGroupIndexBySnippetID[snippet.id] = groupIdx
            }
        }

        var backupSnippetIDs = Set<UUID>()
        for group in backup {
            for snippet in group.snippets {
                backupSnippetIDs.insert(snippet.id)
            }
        }

        var handledBackupIDs = Set<UUID>()
        for backupGroup in backup {
            let selectedInGroup = backupGroup.snippets.filter { snippet in
                selectedSnippetIDs.contains(snippet.id) && handledBackupIDs.insert(snippet.id).inserted
            }
            guard !selectedInGroup.isEmpty else { continue }

            let targetGroupIndex: Int
            if let matchIndex = result.firstIndex(where: { $0.id == backupGroup.id })
                ?? result.firstIndex(where: { $0.name == backupGroup.name }) {
                targetGroupIndex = matchIndex
            } else {
                var newGroup = backupGroup
                newGroup.snippets = []
                result.append(newGroup)
                targetGroupIndex = result.count - 1
            }

            for backupSnippet in selectedInGroup {
                if let existingGroupIdx = currentGroupIndexBySnippetID[backupSnippet.id],
                   let existingSnippetIdx = result[existingGroupIdx].snippets
                       .firstIndex(where: { $0.id == backupSnippet.id }) {
                    if existingGroupIdx == targetGroupIndex {
                        result[existingGroupIdx].snippets[existingSnippetIdx] = backupSnippet
                    } else {
                        result[existingGroupIdx].snippets.remove(at: existingSnippetIdx)
                        result[targetGroupIndex].snippets.append(backupSnippet)
                        currentGroupIndexBySnippetID[backupSnippet.id] = targetGroupIndex
                    }
                } else {
                    result[targetGroupIndex].snippets.append(backupSnippet)
                    currentGroupIndexBySnippetID[backupSnippet.id] = targetGroupIndex
                }
            }
        }

        let removedIDs = selectedSnippetIDs.subtracting(backupSnippetIDs)
        if !removedIDs.isEmpty {
            for groupIdx in result.indices {
                result[groupIdx].snippets.removeAll { removedIDs.contains($0.id) }
            }
        }

        return result
    }

    // MARK: - Three-Way Merge

    /// Per-item resolution choice offered to the user for true concurrent conflicts
    /// or two-way fallback items.
    public enum ConflictResolutionChoice: String, Equatable, CaseIterable, Hashable {
        case local
        case remote
        case keepBoth
    }

    /// Which side(s) produced an auto-merged change relative to the common base snapshot.
    public enum MergeSide: String, Equatable, Hashable {
        case local
        case remote
        case both
    }

    /// Why an item requires explicit user resolution.
    public enum ConflictKind: String, Equatable, Hashable {
        /// Both local and remote modified (or added) the same item differently.
        case bothModified
        /// Local modified the item while remote deleted it.
        case localModifiedRemoteDeleted
        /// Local deleted the item while remote modified it.
        case localDeletedRemoteModified
        /// No usable common base snapshot was available, so the two-way difference requires selection.
        case twoWayDifference
    }

    /// Classification of a single changed item in a three-way (or fallback two-way) merge.
    public enum ThreeWayItemStatus: Equatable, Hashable {
        case autoMerged(side: MergeSide)
        case conflict(ConflictKind)
    }

    /// Per-snippet (or secret metadata) record produced by three-way merge analysis.
    public struct ThreeWaySnippetItem: Equatable {
        public let snippetID: UUID
        public let groupName: String
        public let snippetTitle: String
        public let triggerKeyword: String
        public let kind: ChangeKind
        public let status: ThreeWayItemStatus
        public let baseSummary: String?
        public let localSummary: String?
        public let remoteSummary: String?
        public let isSecret: Bool

        public var isConflict: Bool {
            if case .conflict = status { return true }
            return false
        }

        public var isAutoMerged: Bool { !isConflict }

        public init(
            snippetID: UUID,
            groupName: String,
            snippetTitle: String,
            triggerKeyword: String,
            kind: ChangeKind,
            status: ThreeWayItemStatus,
            baseSummary: String?,
            localSummary: String?,
            remoteSummary: String?,
            isSecret: Bool
        ) {
            self.snippetID = snippetID
            self.groupName = groupName
            self.snippetTitle = snippetTitle
            self.triggerKeyword = triggerKeyword
            self.kind = kind
            self.status = status
            self.baseSummary = baseSummary
            self.localSummary = localSummary
            self.remoteSummary = remoteSummary
            self.isSecret = isSecret
        }
    }

    /// Result of `LibraryDiff.mergeThreeWay(base:local:remote:)` or `twoWayConflictReview(local:remote:)`.
    public struct ThreeWayMergeResult: Equatable {
        /// Auto-merged document (conflicted items default to local until `applying(choices:)` is called).
        public let mergedDocument: SnippetDocument
        /// Every snippet or secret that changed relative to base (or differed between local and remote).
        public let items: [ThreeWaySnippetItem]
        /// `true` when computed against a common base snapshot; `false` when falling back to two-way review.
        public let hasBaseSnapshot: Bool
        public let localDocument: SnippetDocument
        public let remoteDocument: SnippetDocument
        public let baseDocument: SnippetDocument?

        public var conflicts: [ThreeWaySnippetItem] { items.filter(\.isConflict) }
        public var autoMergedItems: [ThreeWaySnippetItem] { items.filter(\.isAutoMerged) }
        public var hasConflicts: Bool { items.contains(where: \.isConflict) }
        public var conflictCount: Int { conflicts.count }
        public var autoMergedCount: Int { autoMergedItems.count }

        public init(
            mergedDocument: SnippetDocument,
            items: [ThreeWaySnippetItem],
            hasBaseSnapshot: Bool,
            localDocument: SnippetDocument,
            remoteDocument: SnippetDocument,
            baseDocument: SnippetDocument?
        ) {
            self.mergedDocument = mergedDocument
            self.items = items
            self.hasBaseSnapshot = hasBaseSnapshot
            self.localDocument = localDocument
            self.remoteDocument = remoteDocument
            self.baseDocument = baseDocument
        }

        /// Projects `items` into a standard `LibraryDiff` grouped by `groupName` for compatibility
        /// with diff summaries and table presentation.
        public func asLibraryDiff() -> LibraryDiff {
            var orderedGroupNames: [String] = []
            var seen = Set<String>()
            var changesByGroup: [String: [SnippetChange]] = [:]
            for item in items {
                if seen.insert(item.groupName).inserted {
                    orderedGroupNames.append(item.groupName)
                }
                let change = SnippetChange(
                    snippetID: item.snippetID,
                    groupName: item.groupName,
                    snippetTitle: item.snippetTitle,
                    triggerKeyword: item.triggerKeyword,
                    kind: item.kind,
                    beforeSummary: item.localSummary ?? item.baseSummary,
                    afterSummary: item.remoteSummary,
                    isSecret: item.isSecret
                )
                changesByGroup[item.groupName, default: []].append(change)
            }
            let groupDiffs = orderedGroupNames.compactMap { name -> GroupDiff? in
                guard let changes = changesByGroup[name], !changes.isEmpty else { return nil }
                return GroupDiff(groupName: name, changes: changes)
            }
            return LibraryDiff(groups: groupDiffs)
        }

        /// Produces the final `SnippetDocument` by keeping all auto-merged changes and applying
        /// per-item `choices` to conflicted items. Any conflicted item omitted from `choices`
        /// defaults to `.local` (in three-way mode) or `.keepBoth` (in two-way fallback mode).
        public func applying(choices: [UUID: ConflictResolutionChoice]) -> SnippetDocument {
            LibraryDiff.buildResolvedDocument(
                base: baseDocument,
                local: localDocument,
                remote: remoteDocument,
                items: items,
                hasBaseSnapshot: hasBaseSnapshot,
                choices: choices
            )
        }
    }

    private struct SnippetPlacement {
        let groupID: UUID
        let groupName: String
        let snippet: SnippetModel
    }

    /// True three-way merge comparing `local` and `remote` against their common ancestor `base`.
    ///
    /// - One-sided edits, additions, moves, and deletions are auto-merged without relying on
    ///   `updatedAt` timestamps and without resurrecting deleted snippets or groups.
    /// - Concurrent edits to the same snippet/secret, or edit-vs-delete on opposite sides, are
    ///   marked as `.conflict(...)` so the user can choose `.local`, `.remote`, or `.keepBoth`.
    public static func mergeThreeWay(
        base: SnippetDocument,
        local: SnippetDocument,
        remote: SnippetDocument
    ) -> ThreeWayMergeResult {
        let baseSnippets = indexSnippets(in: base.groups)
        let localSnippets = indexSnippets(in: local.groups)
        let remoteSnippets = indexSnippets(in: remote.groups)

        let orderedSnippetIDs = orderedUniqueIDs(
            local.groups.flatMap { $0.snippets.map(\.id) },
            remote.groups.flatMap { $0.snippets.map(\.id) },
            base.groups.flatMap { $0.snippets.map(\.id) }
        )

        var items: [ThreeWaySnippetItem] = []

        for id in orderedSnippetIDs {
            let b = baseSnippets[id]
            let l = localSnippets[id]
            let r = remoteSnippets[id]

            if let item = classifySnippetThreeWay(id: id, base: b, local: l, remote: r) {
                items.append(item)
            }
        }

        let baseSecrets = Dictionary(base.secrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let localSecrets = Dictionary(local.secrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remoteSecrets = Dictionary(remote.secrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let orderedSecretIDs = orderedUniqueIDs(
            local.secrets.map(\.id),
            remote.secrets.map(\.id),
            base.secrets.map(\.id)
        )

        for id in orderedSecretIDs {
            if let item = classifySecretThreeWay(
                id: id,
                base: baseSecrets[id],
                local: localSecrets[id],
                remote: remoteSecrets[id]
            ) {
                items.append(item)
            }
        }

        let mergedDocument = buildResolvedDocument(
            base: base,
            local: local,
            remote: remote,
            items: items,
            hasBaseSnapshot: true,
            choices: [:]
        )

        return ThreeWayMergeResult(
            mergedDocument: mergedDocument,
            items: items,
            hasBaseSnapshot: true,
            localDocument: local,
            remoteDocument: remote,
            baseDocument: base
        )
    }

    /// Whether `base` can be the common ancestor of a sync conflict between `local` and `remote`.
    ///
    /// Sync tools leave a conflict copy only when both sides changed. When every edit or deletion
    /// is on one side, `base` is just the other side's latest version, and a three-way merge would
    /// silently drop that side's edits. Additions are ignored: merging them never loses anything.
    static func bothSidesDiverged(
        from base: SnippetDocument,
        local: SnippetDocument,
        remote: SnippetDocument
    ) -> Bool {
        let edits = mergeThreeWay(base: base, local: local, remote: remote).items.filter { $0.kind != .added }
        guard !edits.isEmpty else { return true }
        return !edits.allSatisfy { $0.status == .autoMerged(side: .remote) }
            && !edits.allSatisfy { $0.status == .autoMerged(side: .local) }
    }

    /// Two-way fallback used when the library has no usable device-local base snapshot.
    ///
    /// Every differing snippet or secret between `local` and `remote` is classified as
    /// `.conflict(.twoWayDifference)` so the user can choose `.local`, `.remote`, or `.keepBoth`
    /// per item without silently dropping edits or guessing deletions.
    public static func twoWayConflictReview(
        local: SnippetDocument,
        remote: SnippetDocument
    ) -> ThreeWayMergeResult {
        let localSnippets = indexSnippets(in: local.groups)
        let remoteSnippets = indexSnippets(in: remote.groups)

        let orderedSnippetIDs = orderedUniqueIDs(
            local.groups.flatMap { $0.snippets.map(\.id) },
            remote.groups.flatMap { $0.snippets.map(\.id) },
            []
        )

        var items: [ThreeWaySnippetItem] = []

        for id in orderedSnippetIDs {
            let l = localSnippets[id]
            let r = remoteSnippets[id]
            switch (l, r) {
            case (let localP?, let remoteP?):
                let sameGroup = localP.groupID == remoteP.groupID || localP.groupName == remoteP.groupName
                if sameGroup && localP.snippet == remoteP.snippet { continue }
                items.append(ThreeWaySnippetItem(
                    snippetID: id,
                    groupName: localP.groupName,
                    snippetTitle: displayTitle(for: localP.snippet),
                    triggerKeyword: localP.snippet.triggerKeyword,
                    kind: .modified,
                    status: .conflict(.twoWayDifference),
                    baseSummary: nil,
                    localSummary: summary(for: localP.snippet),
                    remoteSummary: summary(for: remoteP.snippet),
                    isSecret: localP.snippet.isSecret
                ))
            case (nil, let remoteP?):
                items.append(ThreeWaySnippetItem(
                    snippetID: id,
                    groupName: remoteP.groupName,
                    snippetTitle: displayTitle(for: remoteP.snippet),
                    triggerKeyword: remoteP.snippet.triggerKeyword,
                    kind: .added,
                    status: .conflict(.twoWayDifference),
                    baseSummary: nil,
                    localSummary: nil,
                    remoteSummary: summary(for: remoteP.snippet),
                    isSecret: remoteP.snippet.isSecret
                ))
            case (let localP?, nil):
                items.append(ThreeWaySnippetItem(
                    snippetID: id,
                    groupName: localP.groupName,
                    snippetTitle: displayTitle(for: localP.snippet),
                    triggerKeyword: localP.snippet.triggerKeyword,
                    kind: .removed,
                    status: .conflict(.twoWayDifference),
                    baseSummary: nil,
                    localSummary: summary(for: localP.snippet),
                    remoteSummary: nil,
                    isSecret: localP.snippet.isSecret
                ))
            case (nil, nil):
                break
            }
        }

        let localSecrets = Dictionary(local.secrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remoteSecrets = Dictionary(remote.secrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedSecretIDs = orderedUniqueIDs(local.secrets.map(\.id), remote.secrets.map(\.id), [])

        for id in orderedSecretIDs {
            let l = localSecrets[id]
            let r = remoteSecrets[id]
            switch (l, r) {
            case (let localS?, let remoteS?):
                if localS == remoteS { continue }
                let adapter = localS.snippetAdapter
                items.append(ThreeWaySnippetItem(
                    snippetID: id,
                    groupName: "Secrets",
                    snippetTitle: displayTitle(for: adapter),
                    triggerKeyword: "",
                    kind: .modified,
                    status: .conflict(.twoWayDifference),
                    baseSummary: nil,
                    localSummary: summary(for: adapter),
                    remoteSummary: summary(for: remoteS.snippetAdapter),
                    isSecret: true
                ))
            case (nil, let remoteS?):
                let adapter = remoteS.snippetAdapter
                items.append(ThreeWaySnippetItem(
                    snippetID: id,
                    groupName: "Secrets",
                    snippetTitle: displayTitle(for: adapter),
                    triggerKeyword: "",
                    kind: .added,
                    status: .conflict(.twoWayDifference),
                    baseSummary: nil,
                    localSummary: nil,
                    remoteSummary: summary(for: adapter),
                    isSecret: true
                ))
            case (let localS?, nil):
                let adapter = localS.snippetAdapter
                items.append(ThreeWaySnippetItem(
                    snippetID: id,
                    groupName: "Secrets",
                    snippetTitle: displayTitle(for: adapter),
                    triggerKeyword: "",
                    kind: .removed,
                    status: .conflict(.twoWayDifference),
                    baseSummary: nil,
                    localSummary: summary(for: adapter),
                    remoteSummary: nil,
                    isSecret: true
                ))
            case (nil, nil):
                break
            }
        }

        let defaultMerged = buildResolvedDocument(
            base: nil,
            local: local,
            remote: remote,
            items: items,
            hasBaseSnapshot: false,
            choices: [:]
        )

        return ThreeWayMergeResult(
            mergedDocument: defaultMerged,
            items: items,
            hasBaseSnapshot: false,
            localDocument: local,
            remoteDocument: remote,
            baseDocument: nil
        )
    }

    private static func classifySnippetThreeWay(
        id: UUID,
        base: SnippetPlacement?,
        local: SnippetPlacement?,
        remote: SnippetPlacement?
    ) -> ThreeWaySnippetItem? {
        let localSameAsBase = placementsEqual(local, base)
        let remoteSameAsBase = placementsEqual(remote, base)
        let localSameAsRemote = placementsEqual(local, remote)

        if localSameAsBase && remoteSameAsBase {
            return nil
        }

        let representative = local ?? remote ?? base
        guard let rep = representative else { return nil }

        let baseSum = base.map { summary(for: $0.snippet) }
        let localSum = local.map { summary(for: $0.snippet) }
        let remoteSum = remote.map { summary(for: $0.snippet) }

        if localSameAsRemote {
            let kind: ChangeKind
            if base == nil {
                kind = .added
            } else if local == nil {
                kind = .removed
            } else {
                kind = .modified
            }
            return ThreeWaySnippetItem(
                snippetID: id,
                groupName: rep.groupName,
                snippetTitle: displayTitle(for: rep.snippet),
                triggerKeyword: rep.snippet.triggerKeyword,
                kind: kind,
                status: .autoMerged(side: .both),
                baseSummary: baseSum,
                localSummary: localSum,
                remoteSummary: remoteSum,
                isSecret: rep.snippet.isSecret
            )
        }

        if localSameAsBase {
            let kind: ChangeKind = base == nil ? .added : (remote == nil ? .removed : .modified)
            let display = remote ?? rep
            return ThreeWaySnippetItem(
                snippetID: id,
                groupName: display.groupName,
                snippetTitle: displayTitle(for: display.snippet),
                triggerKeyword: display.snippet.triggerKeyword,
                kind: kind,
                status: .autoMerged(side: .remote),
                baseSummary: baseSum,
                localSummary: localSum,
                remoteSummary: remoteSum,
                isSecret: display.snippet.isSecret
            )
        }

        if remoteSameAsBase {
            let kind: ChangeKind = base == nil ? .added : (local == nil ? .removed : .modified)
            let display = local ?? rep
            return ThreeWaySnippetItem(
                snippetID: id,
                groupName: display.groupName,
                snippetTitle: displayTitle(for: display.snippet),
                triggerKeyword: display.snippet.triggerKeyword,
                kind: kind,
                status: .autoMerged(side: .local),
                baseSummary: baseSum,
                localSummary: localSum,
                remoteSummary: remoteSum,
                isSecret: display.snippet.isSecret
            )
        }

        // Both sides diverged from base and differ from each other -> true conflict.
        let conflictKind: ConflictKind
        let changeKind: ChangeKind
        switch (local, remote) {
        case (.some, .none):
            conflictKind = .localModifiedRemoteDeleted
            changeKind = .removed
        case (.none, .some):
            conflictKind = .localDeletedRemoteModified
            changeKind = .modified
        case (.some, .some):
            conflictKind = .bothModified
            changeKind = .modified
        case (.none, .none):
            return nil
        }

        return ThreeWaySnippetItem(
            snippetID: id,
            groupName: rep.groupName,
            snippetTitle: displayTitle(for: rep.snippet),
            triggerKeyword: rep.snippet.triggerKeyword,
            kind: changeKind,
            status: .conflict(conflictKind),
            baseSummary: baseSum,
            localSummary: localSum,
            remoteSummary: remoteSum,
            isSecret: rep.snippet.isSecret
        )
    }

    private static func classifySecretThreeWay(
        id: UUID,
        base: SecretModel?,
        local: SecretModel?,
        remote: SecretModel?
    ) -> ThreeWaySnippetItem? {
        let localSameAsBase = local == base
        let remoteSameAsBase = remote == base
        let localSameAsRemote = local == remote
        if localSameAsBase && remoteSameAsBase { return nil }

        guard let rep = local ?? remote ?? base else { return nil }
        let repAdapter = rep.snippetAdapter
        let baseSum = base.map { summary(for: $0.snippetAdapter) }
        let localSum = local.map { summary(for: $0.snippetAdapter) }
        let remoteSum = remote.map { summary(for: $0.snippetAdapter) }

        if localSameAsRemote {
            let kind: ChangeKind = base == nil ? .added : (local == nil ? .removed : .modified)
            return ThreeWaySnippetItem(
                snippetID: id,
                groupName: "Secrets",
                snippetTitle: displayTitle(for: repAdapter),
                triggerKeyword: "",
                kind: kind,
                status: .autoMerged(side: .both),
                baseSummary: baseSum,
                localSummary: localSum,
                remoteSummary: remoteSum,
                isSecret: true
            )
        }
        if localSameAsBase {
            let kind: ChangeKind = base == nil ? .added : (remote == nil ? .removed : .modified)
            return ThreeWaySnippetItem(
                snippetID: id,
                groupName: "Secrets",
                snippetTitle: displayTitle(for: (remote ?? rep).snippetAdapter),
                triggerKeyword: "",
                kind: kind,
                status: .autoMerged(side: .remote),
                baseSummary: baseSum,
                localSummary: localSum,
                remoteSummary: remoteSum,
                isSecret: true
            )
        }
        if remoteSameAsBase {
            let kind: ChangeKind = base == nil ? .added : (local == nil ? .removed : .modified)
            return ThreeWaySnippetItem(
                snippetID: id,
                groupName: "Secrets",
                snippetTitle: displayTitle(for: (local ?? rep).snippetAdapter),
                triggerKeyword: "",
                kind: kind,
                status: .autoMerged(side: .local),
                baseSummary: baseSum,
                localSummary: localSum,
                remoteSummary: remoteSum,
                isSecret: true
            )
        }

        let conflictKind: ConflictKind
        let changeKind: ChangeKind
        switch (local, remote) {
        case (.some, .none):
            conflictKind = .localModifiedRemoteDeleted
            changeKind = .removed
        case (.none, .some):
            conflictKind = .localDeletedRemoteModified
            changeKind = .modified
        case (.some, .some):
            conflictKind = .bothModified
            changeKind = .modified
        case (.none, .none):
            return nil
        }

        return ThreeWaySnippetItem(
            snippetID: id,
            groupName: "Secrets",
            snippetTitle: displayTitle(for: repAdapter),
            triggerKeyword: "",
            kind: changeKind,
            status: .conflict(conflictKind),
            baseSummary: baseSum,
            localSummary: localSum,
            remoteSummary: remoteSum,
            isSecret: true
        )
    }

    private static func buildResolvedDocument(
        base: SnippetDocument?,
        local: SnippetDocument,
        remote: SnippetDocument,
        items: [ThreeWaySnippetItem],
        hasBaseSnapshot: Bool,
        choices: [UUID: ConflictResolutionChoice]
    ) -> SnippetDocument {
        let itemByID = Dictionary(items.map { ($0.snippetID, $0) }, uniquingKeysWith: { first, _ in first })
        let localSnippets = indexSnippets(in: local.groups)
        let remoteSnippets = indexSnippets(in: remote.groups)
        let baseSnippets = base.map { indexSnippets(in: $0.groups) } ?? [:]

        // Build merged group shells (empty snippets arrays) preserving three-way group metadata
        // and omitting groups cleanly deleted on one side when base exists.
        var mergedGroups = mergeGroupShells(base: base?.groups, local: local.groups, remote: remote.groups)

        let groupTemplatesByID: [UUID: SnippetGroup] = {
            var map: [UUID: SnippetGroup] = [:]
            for g in local.groups where map[g.id] == nil { map[g.id] = g }
            for g in remote.groups where map[g.id] == nil { map[g.id] = g }
            if let base {
                for g in base.groups where map[g.id] == nil { map[g.id] = g }
            }
            return map
        }()

        func ensureGroupIndex(for placement: SnippetPlacement) -> Int {
            if let idx = mergedGroups.firstIndex(where: { $0.id == placement.groupID })
                ?? mergedGroups.firstIndex(where: { $0.name == placement.groupName }) {
                return idx
            }
            var template = groupTemplatesByID[placement.groupID] ?? SnippetGroup(id: placement.groupID, name: placement.groupName)
            template.snippets = []
            mergedGroups.append(template)
            return mergedGroups.count - 1
        }

        let orderedSnippetIDs = orderedUniqueIDs(
            local.groups.flatMap { $0.snippets.map(\.id) },
            remote.groups.flatMap { $0.snippets.map(\.id) },
            base?.groups.flatMap { $0.snippets.map(\.id) } ?? []
        )

        for id in orderedSnippetIDs {
            let l = localSnippets[id]
            let r = remoteSnippets[id]
            let b = baseSnippets[id]

            guard let item = itemByID[id] else {
                // Unchanged on both sides: retain local (or base/remote) copy.
                if let unchanged = l ?? r ?? b {
                    let idx = ensureGroupIndex(for: unchanged)
                    mergedGroups[idx].snippets.append(unchanged.snippet)
                }
                continue
            }

            switch item.status {
            case .autoMerged(let side):
                let chosen: SnippetPlacement?
                switch side {
                case .local, .both: chosen = l
                case .remote: chosen = r
                }
                if let chosen {
                    let idx = ensureGroupIndex(for: chosen)
                    mergedGroups[idx].snippets.append(chosen.snippet)
                }
            case .conflict:
                let defaultChoice: ConflictResolutionChoice = hasBaseSnapshot ? .local : .keepBoth
                let resolution = choices[id] ?? defaultChoice
                switch resolution {
                case .local:
                    if let l {
                        let idx = ensureGroupIndex(for: l)
                        mergedGroups[idx].snippets.append(l.snippet)
                    }
                case .remote:
                    if let r {
                        let idx = ensureGroupIndex(for: r)
                        mergedGroups[idx].snippets.append(r.snippet)
                    }
                case .keepBoth:
                    switch (l, r) {
                    case (let localP?, let remoteP?):
                        let localIdx = ensureGroupIndex(for: localP)
                        mergedGroups[localIdx].snippets.append(localP.snippet)
                        let remoteIdx = ensureGroupIndex(for: remoteP)
                        let duplicated = duplicateSnippetForKeepBoth(remoteP.snippet, collidingWith: localP.snippet)
                        mergedGroups[remoteIdx].snippets.append(duplicated)
                    case (let localP?, nil):
                        let localIdx = ensureGroupIndex(for: localP)
                        mergedGroups[localIdx].snippets.append(localP.snippet)
                    case (nil, let remoteP?):
                        let remoteIdx = ensureGroupIndex(for: remoteP)
                        mergedGroups[remoteIdx].snippets.append(remoteP.snippet)
                    case (nil, nil):
                        break
                    }
                }
            }
        }

        // Resolve secrets metadata (never secret values).
        let localSecrets = Dictionary(local.secrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remoteSecrets = Dictionary(remote.secrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let baseSecrets = Dictionary((base?.secrets ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedSecretIDs = orderedUniqueIDs(
            local.secrets.map(\.id),
            remote.secrets.map(\.id),
            base?.secrets.map(\.id) ?? []
        )

        var mergedSecrets: [SecretModel] = []
        for id in orderedSecretIDs {
            let l = localSecrets[id]
            let r = remoteSecrets[id]
            let b = baseSecrets[id]
            guard let item = itemByID[id] else {
                if let unchanged = l ?? r ?? b {
                    mergedSecrets.append(unchanged)
                }
                continue
            }
            switch item.status {
            case .autoMerged(let side):
                let chosen: SecretModel? = (side == .remote) ? r : l
                if let chosen { mergedSecrets.append(chosen) }
            case .conflict:
                let defaultChoice: ConflictResolutionChoice = hasBaseSnapshot ? .local : .keepBoth
                let resolution = choices[id] ?? defaultChoice
                switch resolution {
                case .local:
                    if let l { mergedSecrets.append(l) }
                case .remote:
                    if let r { mergedSecrets.append(r) }
                case .keepBoth:
                    // Secret values live in SecretStore keyed by UUID; never fabricate an orphan secret UUID.
                    if let surviving = l ?? r {
                        mergedSecrets.append(surviving)
                    }
                }
            }
        }

        let schemaVersion = max(
            local.schemaVersion,
            remote.schemaVersion,
            base?.schemaVersion ?? SnippetDocument.currentSchemaVersion,
            SnippetDocument.currentSchemaVersion
        )
        return SnippetDocument(schemaVersion: schemaVersion, groups: mergedGroups, secrets: mergedSecrets)
    }

    private static func mergeGroupShells(
        base: [SnippetGroup]?,
        local: [SnippetGroup],
        remote: [SnippetGroup]
    ) -> [SnippetGroup] {
        guard let base else {
            var shells = local.map { group -> SnippetGroup in
                var copy = group
                copy.snippets = []
                return copy
            }
            for remoteGroup in remote {
                let exists = shells.contains { $0.id == remoteGroup.id || $0.name == remoteGroup.name }
                if !exists {
                    var copy = remoteGroup
                    copy.snippets = []
                    shells.append(copy)
                }
            }
            return shells
        }

        let baseByID = Dictionary(base.map { ($0.id, stripSnippets($0)) }, uniquingKeysWith: { first, _ in first })
        let localByID = Dictionary(local.map { ($0.id, stripSnippets($0)) }, uniquingKeysWith: { first, _ in first })
        let remoteByID = Dictionary(remote.map { ($0.id, stripSnippets($0)) }, uniquingKeysWith: { first, _ in first })

        let orderedIDs = orderedUniqueIDs(local.map(\.id), remote.map(\.id), base.map(\.id))
        var shells: [SnippetGroup] = []
        for id in orderedIDs {
            let b = baseByID[id]
            let l = localByID[id]
            let r = remoteByID[id]
            switch (b, l, r) {
            case (.none, let lg?, _):
                shells.append(lg)
            case (.none, .none, let rg?):
                shells.append(rg)
            case (.some(let bg), let lg?, let rg?):
                if lg == bg && rg != bg {
                    shells.append(rg)
                } else {
                    shells.append(lg)
                }
            case (.some(let bg), let lg?, .none):
                // Deleted on remote; keep only if local modified the group metadata.
                if lg != bg {
                    shells.append(lg)
                }
            case (.some(let bg), .none, let rg?):
                // Deleted on local; keep only if remote modified the group metadata.
                if rg != bg {
                    shells.append(rg)
                }
            case (_, .none, .none):
                break
            }
        }
        return shells
    }

    private static func stripSnippets(_ group: SnippetGroup) -> SnippetGroup {
        var copy = group
        copy.snippets = []
        return copy
    }

    private static func indexSnippets(in groups: [SnippetGroup]) -> [UUID: SnippetPlacement] {
        var map: [UUID: SnippetPlacement] = [:]
        for group in groups {
            for snippet in group.snippets where map[snippet.id] == nil {
                map[snippet.id] = SnippetPlacement(
                    groupID: group.id,
                    groupName: group.name,
                    snippet: snippet
                )
            }
        }
        return map
    }

    private static func placementsEqual(_ lhs: SnippetPlacement?, _ rhs: SnippetPlacement?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let l?, let r?):
            let sameGroup = l.groupID == r.groupID || l.groupName == r.groupName
            return sameGroup && l.snippet == r.snippet
        default:
            return false
        }
    }

    private static func orderedUniqueIDs(_ first: [UUID], _ second: [UUID], _ third: [UUID]) -> [UUID] {
        var result: [UUID] = []
        var seen = Set<UUID>()
        for id in first where seen.insert(id).inserted { result.append(id) }
        for id in second where seen.insert(id).inserted { result.append(id) }
        for id in third where seen.insert(id).inserted { result.append(id) }
        return result
    }

    private static func duplicateSnippetForKeepBoth(
        _ remote: SnippetModel,
        collidingWith local: SnippetModel
    ) -> SnippetModel {
        let baseTitle = remote.title.isEmpty ? remote.displayTitle : remote.title
        let resolvedTitle = baseTitle == (local.title.isEmpty ? local.displayTitle : local.title)
            ? "\(baseTitle) (Remote)"
            : remote.title
        return SnippetModel(
            id: UUID(),
            title: resolvedTitle,
            label: remote.label,
            triggerKeyword: remote.triggerKeyword,
            triggerAliases: remote.triggerAliases,
            replacementText: remote.replacementText,
            isCaseSensitive: remote.isCaseSensitive,
            propagateCase: remote.propagateCase,
            caseModeOverride: remote.caseModeOverride,
            requireWordBoundary: remote.requireWordBoundary,
            delimiterModeOverride: remote.delimiterModeOverride,
            isPlainText: remote.isPlainText,
            contentFormat: remote.contentFormat,
            enabled: remote.enabled,
            imagePath: remote.imagePath,
            rtfdPath: remote.rtfdPath,
            createdAt: remote.createdAt,
            updatedAt: remote.updatedAt,
            usageCount: remote.usageCount,
            tags: remote.tags,
            includeApps: remote.includeApps,
            excludeApps: remote.excludeApps,
            includeWindowTitles: remote.includeWindowTitles,
            excludeWindowTitles: remote.excludeWindowTitles,
            includeWindowTitleRegexes: remote.includeWindowTitleRegexes,
            excludeWindowTitleRegexes: remote.excludeWindowTitleRegexes,
            includeURLs: remote.includeURLs,
            excludeURLs: remote.excludeURLs,
            includeExecPatterns: remote.includeExecPatterns,
            excludeExecPatterns: remote.excludeExecPatterns,
            aiTransform: remote.aiTransform,
            isRegexTrigger: remote.isRegexTrigger,
            isSecret: remote.isSecret,
            isParameterizedTrigger: remote.isParameterizedTrigger,
            isPinned: remote.isPinned,
            ignoreGroupAffixes: remote.ignoreGroupAffixes
        )
    }

    private static func displayTitle(for snippet: SnippetModel) -> String {
        let candidate = snippet.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty { return candidate }
        if !snippet.triggerKeyword.isEmpty { return snippet.triggerKeyword }
        return "Untitled"
    }

    private static func summary(for snippet: SnippetModel) -> String {
        if snippet.isSecret {
            return snippet.maskedReplacement
        }
        if snippet.isImageSnippet {
            return "[Image: \(snippet.imagePath)]"
        }
        let oneLine = snippet.replacementText
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if oneLine.count > 120 {
            return String(oneLine.prefix(120)) + "…"
        }
        return oneLine
    }
}
