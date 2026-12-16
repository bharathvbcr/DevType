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
