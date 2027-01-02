import CryptoKit
import Foundation

extension SnippetStore {
    /// §1.10: `.merge` shim preserving the original signature.
    @discardableResult
    public func importGroups(_ imported: [SnippetGroup]) -> SaveOutcome {
        importGroups(imported, mode: .merge).outcome
    }

    /// §1.10: the old implementation did `current[idx] = group`, so importing an
    /// Espanso `base.yml` (group name = file basename) or a TextExpander group
    /// called "General" replaced the user's default group wholesale. Merge is now
    /// the default and never drops a local snippet.
    @discardableResult
    public func importGroups(_ imported: [SnippetGroup], mode: ImportMode) -> ImportSummary {
        withRMWLock {
            let result = importGroupsSerialized(imported, mode: mode)
            return (result.summary, result.notify)
        }
    }

    /// Caller owns `rmwLock`. Shared by the ordinary group API and the image
    /// promotion transaction so orphan collection cannot observe a promoted
    /// attachment before its library reference commits.
    private func importGroupsSerialized(
        _ imported: [SnippetGroup],
        mode: ImportMode,
        groupCapabilities: [MergeFieldCapabilities]? = nil
    ) -> (summary: ImportSummary, notify: (() -> Void)?) {
        var current = loadGroups()
        var created: [String] = []
        var updatedGroups: [String] = []
        var added = 0
        var changed = 0
        var unchanged = 0

        for (groupIndex, group) in imported.enumerated() {
            let capabilities: MergeFieldCapabilities
            if let groupCapabilities, groupCapabilities.indices.contains(groupIndex) {
                capabilities = groupCapabilities[groupIndex]
            } else {
                capabilities = .allNative
            }

            switch mode {
            case .intoNewGroup:
                var copy = group
                // "Duplicate" is a new library entity, not another occurrence of the vendor's
                // stable UUID. Repeating the same import must therefore create a fresh identity
                // every time, even when the first vendor UUID did not collide yet.
                copy.id = Self.freshGroupID(excluding: current)
                copy.name = Self.uniqueGroupName(base: group.name, existing: current.map(\.name))
                added += copy.snippets.count
                current.append(copy)
                created.append(copy.name)

            case .replaceGroup:
                if let idx = Self.importTargetIndex(for: group, in: current) {
                    added += group.snippets.count
                    var replacement = group
                    // Replacement keeps the local entity's identity; importing a vendor UUID
                    // must not invalidate selection/restoration state or collide with a peer.
                    replacement.id = current[idx].id
                    current[idx] = replacement
                    updatedGroups.append(group.name)
                } else {
                    var copy = group
                    if current.contains(where: { $0.id == copy.id }) {
                        copy.id = Self.freshGroupID(excluding: current)
                    }
                    added += group.snippets.count
                    current.append(copy)
                    created.append(group.name)
                }

            case .merge:
                if let idx = Self.importTargetIndex(for: group, in: current) {
                    let scopeChanged = Self.mergeGroupScopes(from: group, into: &current[idx])
                    let starterPackStamped: Bool
                    if current[idx].starterPackID == nil, let packID = group.starterPackID, !packID.isEmpty {
                        current[idx].starterPackID = packID
                        starterPackStamped = true
                    } else {
                        starterPackStamped = false
                    }
                    let result = Self.mergeSnippets(
                        incoming: group.snippets,
                        into: current[idx].snippets,
                        capabilities: capabilities
                    )
                    current[idx].snippets = result.snippets
                    added += result.added
                    changed += result.updated
                    unchanged += result.unchanged
                    if result.added > 0 || result.updated > 0 || scopeChanged || starterPackStamped {
                        updatedGroups.append(current[idx].name)
                    }
                } else {
                    var copy = group
                    if current.contains(where: { $0.id == copy.id }) {
                        copy.id = Self.freshGroupID(excluding: current)
                    }
                    added += group.snippets.count
                    current.append(copy)
                    created.append(group.name)
                }

            case .skipConflicts:
                if let idx = Self.importTargetIndex(for: group, in: current) {
                    let result = Self.mergeSnippets(
                        incoming: group.snippets,
                        into: current[idx].snippets,
                        updateMatches: false
                    )
                    current[idx].snippets = result.snippets
                    added += result.added
                    unchanged += result.unchanged
                    if result.added > 0 {
                        updatedGroups.append(current[idx].name)
                    }
                } else {
                    var copy = group
                    if current.contains(where: { $0.id == copy.id }) {
                        copy.id = Self.freshGroupID(excluding: current)
                    }
                    added += group.snippets.count
                    current.append(copy)
                    created.append(group.name)
                }
            }
        }

        // `rmwLock` is already held for this whole read-modify-write; the public
        // `saveGroups` would try to re-acquire it and deadlock.
        let safetyKind: LibraryBackupStore.Kind?
        if mode == .replaceGroup, !updatedGroups.isEmpty {
            safetyKind = .preReplaceImport
        } else if mode == .merge, changed > 0 {
            safetyKind = .preMergeImport
        } else {
            safetyKind = nil
        }
        let commit = commitGroupsSerialized(current, safetyKind: safetyKind, bypassLatch: false)
        let summary = ImportSummary(
            mode: mode,
            groupsCreated: created,
            groupsUpdated: updatedGroups,
            snippetsAdded: added,
            snippetsUpdated: changed,
            snippetsUnchanged: unchanged,
            outcome: commit.write.outcome
        )
        return (summary, commit.notify)
    }

    /// Preview a prepared source against the store's current library snapshot.
    /// Commit still reloads under `rmwLock`, preserving edits made while the
    /// confirmation sheet is open.
    public func previewImport(_ plan: SnippetImporter.ImportPlan, mode: ImportMode = .merge) -> ImportPreview {
        Self.previewImport(plan, against: loadGroups(), mode: mode)
    }

    /// Precomputes previews for `.merge`, `.skipConflicts`, and `.intoNewGroup`
    /// against a single consistent library snapshot.
    public func previewImportAllModes(_ plan: SnippetImporter.ImportPlan) -> ImportPreviewSet {
        Self.previewImportAllModes(plan, against: loadGroups())
    }

    /// Pure multi-mode preview seam for tests and UI projections.
    public static func previewImportAllModes(
        _ plan: SnippetImporter.ImportPlan,
        against existingGroups: [SnippetGroup]
    ) -> ImportPreviewSet {
        ImportPreviewSet(
            merge: previewImport(plan, against: existingGroups, mode: .merge),
            skipConflicts: previewImport(plan, against: existingGroups, mode: .skipConflicts),
            intoNewGroup: previewImport(plan, against: existingGroups, mode: .intoNewGroup)
        )
    }

    /// Pure preview seam for tests and UI projections. Same-named imported
    /// groups are simulated in order because commit does the same; a trigger in
    /// another group is deliberately not a collision.
    public static func previewImport(
        _ plan: SnippetImporter.ImportPlan,
        against existingGroups: [SnippetGroup],
        mode: ImportMode = .merge
    ) -> ImportPreview {
        var projected = existingGroups
        var items: [ImportPreview.Item] = []
        var createdGroupNames: [String] = []

        for (groupIndex, group) in plan.groups.enumerated() {
            let capabilities = plan.mergeCapabilities(forGroupAt: groupIndex)
            switch mode {
            case .intoNewGroup:
                var copy = group
                copy.id = freshGroupID(excluding: projected)
                copy.name = uniqueGroupName(base: group.name, existing: projected.map(\.name))
                projected.append(copy)
                createdGroupNames.append(copy.name)
                items.append(contentsOf: copy.snippets.map {
                    ImportPreview.Item(snippet: $0, groupName: copy.name, status: .isNew)
                })

            case .replaceGroup:
                if let index = importTargetIndex(for: group, in: projected) {
                    var replacement = group
                    replacement.id = projected[index].id
                    projected[index] = replacement
                } else {
                    var copy = group
                    if projected.contains(where: { $0.id == copy.id }) {
                        copy.id = freshGroupID(excluding: projected)
                    }
                    projected.append(copy)
                    createdGroupNames.append(group.name)
                }
                items.append(contentsOf: group.snippets.map {
                    ImportPreview.Item(snippet: $0, groupName: group.name, status: .isNew)
                })

            case .merge:
                if let index = importTargetIndex(for: group, in: projected) {
                    _ = mergeGroupScopes(from: group, into: &projected[index])
                    let merge = mergeSnippets(
                        incoming: group.snippets,
                        into: projected[index].snippets,
                        capabilities: capabilities
                    )
                    projected[index].snippets = merge.snippets
                    items.append(contentsOf: zip(group.snippets, merge.statuses).map { snippet, status in
                        ImportPreview.Item(snippet: snippet, groupName: projected[index].name, status: status)
                    })
                } else {
                    var copy = group
                    if projected.contains(where: { $0.id == copy.id }) {
                        copy.id = freshGroupID(excluding: projected)
                    }
                    projected.append(copy)
                    createdGroupNames.append(group.name)
                    items.append(contentsOf: group.snippets.map {
                        ImportPreview.Item(snippet: $0, groupName: group.name, status: .isNew)
                    })
                }

            case .skipConflicts:
                if let index = importTargetIndex(for: group, in: projected) {
                    let merge = mergeSnippets(
                        incoming: group.snippets,
                        into: projected[index].snippets,
                        updateMatches: false
                    )
                    projected[index].snippets = merge.snippets
                    items.append(contentsOf: zip(group.snippets, merge.statuses).map { snippet, status in
                        ImportPreview.Item(snippet: snippet, groupName: projected[index].name, status: status)
                    })
                } else {
                    var copy = group
                    if projected.contains(where: { $0.id == copy.id }) {
                        copy.id = freshGroupID(excluding: projected)
                    }
                    projected.append(copy)
                    createdGroupNames.append(group.name)
                    items.append(contentsOf: group.snippets.map {
                        ImportPreview.Item(snippet: $0, groupName: group.name, status: .isNew)
                    })
                }
            }
        }

        return ImportPreview(
            plan: plan,
            mode: mode,
            items: items,
            createdGroupNames: createdGroupNames
        )
    }

    private static func importTargetIndex(for group: SnippetGroup, in groups: [SnippetGroup]) -> Int? {
        if let packID = group.starterPackID, !packID.isEmpty,
           let byPackID = groups.firstIndex(where: {
               $0.starterPackID == packID && $0.id != SnippetDocument.secretGroupID
           }) {
            return byPackID
        }
        return groups.firstIndex { $0.name == group.name && $0.id != SnippetDocument.secretGroupID }
    }

    private static func freshGroupID(excluding groups: [SnippetGroup]) -> UUID {
        let occupied = Set(groups.map(\.id))
        var candidate = UUID()
        while occupied.contains(candidate) { candidate = UUID() }
        return candidate
    }

    /// Merges incoming group-level scope rules onto an existing group without duplicating entries.
    private static func mergeGroupScopes(from incoming: SnippetGroup, into target: inout SnippetGroup) -> Bool {
        var changed = false
        func appendCaseInsensitive(_ values: [String], to destination: inout [String]) {
            for value in values
                where !destination.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
                destination.append(value)
                changed = true
            }
        }
        func appendExact(_ values: [String], to destination: inout [String]) {
            for value in values where !destination.contains(value) {
                destination.append(value)
                changed = true
            }
        }
        appendCaseInsensitive(incoming.includeApps, to: &target.includeApps)
        appendCaseInsensitive(incoming.excludeApps, to: &target.excludeApps)
        appendCaseInsensitive(incoming.includeWindowTitles, to: &target.includeWindowTitles)
        appendCaseInsensitive(incoming.excludeWindowTitles, to: &target.excludeWindowTitles)
        appendExact(incoming.includeWindowTitleRegexes, to: &target.includeWindowTitleRegexes)
        appendExact(incoming.excludeWindowTitleRegexes, to: &target.excludeWindowTitleRegexes)
        appendCaseInsensitive(incoming.includeURLs, to: &target.includeURLs)
        appendCaseInsensitive(incoming.excludeURLs, to: &target.excludeURLs)
        appendExact(incoming.includeExecPatterns, to: &target.includeExecPatterns)
        appendExact(incoming.excludeExecPatterns, to: &target.excludeExecPatterns)
        return changed
    }

    struct MergeResult {
        var snippets: [SnippetModel]
        var added: Int
        var updated: Int
        var unchanged: Int
        var statuses: [ImportPreview.Status]
    }

    private struct TriggerlessMergeKey: Hashable {
        let normalizedTitle: String
        let normalizedReplacement: String

        init(snippet: SnippetModel) {
            self.normalizedTitle = snippet.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            self.normalizedReplacement = snippet.replacementText
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func mergeSnippets(
        incoming: [SnippetModel],
        into local: [SnippetModel],
        updateMatches: Bool = true,
        capabilities: MergeFieldCapabilities = .allNative
    ) -> MergeResult {
        var result = local
        var exactIndex: [String: Int] = [:]
        var foldedIndex: [String: Int] = [:]
        var triggerlessIndex: [TriggerlessMergeKey: Int] = [:]
        for (i, snippet) in result.enumerated() {
            if !snippet.triggerKeyword.isEmpty {
                if exactIndex[snippet.triggerKeyword] == nil {
                    exactIndex[snippet.triggerKeyword] = i
                }
                let folded = snippet.triggerKeyword.lowercased()
                if foldedIndex[folded] == nil {
                    foldedIndex[folded] = i
                }
            } else {
                let key = TriggerlessMergeKey(snippet: snippet)
                if triggerlessIndex[key] == nil {
                    triggerlessIndex[key] = i
                }
            }
        }

        var added = 0
        var updated = 0
        var unchanged = 0
        var statuses: [ImportPreview.Status] = []

        for candidate in incoming {
            let trigger = candidate.triggerKeyword
            let folded = trigger.lowercased()
            let exactMatch = trigger.isEmpty ? nil : exactIndex[trigger]
            let foldedMatch = trigger.isEmpty ? nil : foldedIndex[folded]
            let triggerlessKey = trigger.isEmpty ? TriggerlessMergeKey(snippet: candidate) : nil
            let triggerlessMatch = triggerlessKey.flatMap { triggerlessIndex[$0] }
            let match = exactMatch ?? foldedMatch ?? triggerlessMatch

            guard let idx = match else {
                result.append(candidate)
                let position = result.count - 1
                if !trigger.isEmpty {
                    if exactIndex[trigger] == nil { exactIndex[trigger] = position }
                    if foldedIndex[folded] == nil { foldedIndex[folded] = position }
                } else if let triggerlessKey, triggerlessIndex[triggerlessKey] == nil {
                    triggerlessIndex[triggerlessKey] = position
                }
                added += 1
                statuses.append(.isNew)
                continue
            }

            let localSnippet = result[idx]
            if !updateMatches {
                statuses.append(.isSkipped)
                unchanged += 1
                continue
            }
            var merged = mergedSnippet(
                local: localSnippet,
                incoming: candidate,
                capabilities: capabilities
            )

            // `merged` retains `localSnippet.updatedAt`, so full `SnippetModel`
            // equality compares every persisted field while ignoring `updatedAt`.
            if merged == localSnippet {
                unchanged += 1
                statuses.append(.isSkipped)
            } else {
                merged.updatedAt = Date()
                result[idx] = merged
                updated += 1
                statuses.append(
                    exactMatch != nil || triggerlessMatch != nil || localSnippet.id == candidate.id
                        ? .isUpdate
                        : .isConflict
                )
            }
        }

        return MergeResult(
            snippets: result,
            added: added,
            updated: updated,
            unchanged: unchanged,
            statuses: statuses
        )
    }

    /// Copies `localSnippet` (preserving local identity, enablement, timestamps, usage count,
    /// and `isSecret`) and patches incoming fields according to `capabilities`.
    private static func mergedSnippet(
        local localSnippet: SnippetModel,
        incoming candidate: SnippetModel,
        capabilities: MergeFieldCapabilities
    ) -> SnippetModel {
        var merged = localSnippet

        if !candidate.title.isEmpty { merged.title = candidate.title }
        if !candidate.label.isEmpty { merged.label = candidate.label }

        merged.isCaseSensitive = candidate.isCaseSensitive
        merged.propagateCase = candidate.propagateCase
        merged.caseModeOverride = candidate.caseModeOverride
        merged.delimiterModeOverride = candidate.delimiterModeOverride
        merged.requireWordBoundary = candidate.delimiterModeOverride?.requiresDelimiter ?? candidate.requireWordBoundary

        if capabilities.contains(.pinned) {
            merged.isPinned = candidate.isPinned
        }

        for tag in candidate.tags where !merged.tags.contains(tag) {
            merged.tags.append(tag)
        }

        if !candidate.includeApps.isEmpty { merged.includeApps = candidate.includeApps }
        if !candidate.excludeApps.isEmpty { merged.excludeApps = candidate.excludeApps }
        if !candidate.includeWindowTitles.isEmpty { merged.includeWindowTitles = candidate.includeWindowTitles }
        if !candidate.excludeWindowTitles.isEmpty { merged.excludeWindowTitles = candidate.excludeWindowTitles }
        if !candidate.includeWindowTitleRegexes.isEmpty { merged.includeWindowTitleRegexes = candidate.includeWindowTitleRegexes }
        if !candidate.excludeWindowTitleRegexes.isEmpty { merged.excludeWindowTitleRegexes = candidate.excludeWindowTitleRegexes }
        if !candidate.includeURLs.isEmpty { merged.includeURLs = candidate.includeURLs }
        if !candidate.excludeURLs.isEmpty { merged.excludeURLs = candidate.excludeURLs }
        if !candidate.includeExecPatterns.isEmpty { merged.includeExecPatterns = candidate.includeExecPatterns }
        if !candidate.excludeExecPatterns.isEmpty { merged.excludeExecPatterns = candidate.excludeExecPatterns }

        // Secret values live only in `SecretStore` and must never gain content,
        // attachments, AI transforms, aliases, affixes, or regex/parameterized triggers.
        if !merged.isSecret {
            merged.replacementText = candidate.replacementText
            merged.isPlainText = candidate.isPlainText
            merged.contentFormat = candidate.contentFormat
            // Always replace attachment paths cleanly so text updates clear stale local
            // images or RTFD packages; clear `rtfdPath` whenever `contentFormat != .rtfd`.
            merged.imagePath = candidate.imagePath
            merged.rtfdPath = merged.contentFormat == .rtfd ? candidate.rtfdPath : ""

            if !candidate.aiTransform.isEmpty {
                merged.aiTransform = candidate.aiTransform
            }

            // Not persisted for secrets (see `SnippetModel.encode`), so only non-secrets adopt it.
            merged.invocationMode = candidate.invocationMode

            // Apply parameterized before regex so regex wins on mutual exclusivity,
            // matching `SnippetModel.init`, and apply trigger aliases afterward so
            // `SnippetModel`'s property observers keep aliases valid.
            if capabilities.contains(.parameterizedTrigger) {
                merged.isParameterizedTrigger = candidate.isParameterizedTrigger
            }
            if capabilities.contains(.regexTrigger) {
                merged.isRegexTrigger = candidate.isRegexTrigger
            }
            if capabilities.contains(.ignoreGroupAffixes) {
                merged.ignoreGroupAffixes = candidate.ignoreGroupAffixes
            }

            // A source that carries no aliases (most formats cannot) must not erase the ones
            // the user added locally.
            if !candidate.triggerAliases.isEmpty {
                merged.triggerAliases = candidate.triggerAliases
            }
        }

        return merged
    }

    private static func uniqueGroupName(base: String, existing: [String]) -> String {
        let name = base.isEmpty ? SnippetDocument.defaultGroupName : base
        let taken = Set(existing)
        guard taken.contains(name) else { return name }
        var suffix = 2
        while taken.contains("\(name) \(suffix)") { suffix += 1 }
        return "\(name) \(suffix)"
    }

    /// Convenience for non-preview callers: auto-detect once, prepare a value
    /// plan, then merge that plan into the library.
    @discardableResult
    public func importSnippets(from url: URL) throws -> SnippetImporter.ImportResult {
        let plan = try SnippetImporter.prepareImport(from: url)
        let committed = commitImport(plan, mode: .merge)
        guard committed.summary.outcome.didSave else {
            throw SnippetImporter.ImportError.libraryCommitFailed
        }
        return committed.result
    }

    /// §1.10: same as `importSnippets(from:)` but returns the merge diff.
    public func importSnippets(from url: URL, mode: ImportMode) throws -> (SnippetImporter.ImportResult, ImportSummary) {
        let plan = try SnippetImporter.prepareImport(from: url)
        return commitImport(plan, mode: mode)
    }

    /// Commits the exact parsed value shown in the confirmation sheet. No URL is
    /// retained or read here; the store rebases these groups onto its current
    /// library under the existing serialized read-modify-write boundary.
    public func commitImport(
        _ plan: SnippetImporter.ImportPlan,
        mode: ImportMode
    ) -> (result: SnippetImporter.ImportResult, summary: ImportSummary) {
        withRMWLock {
            let materialized: SnippetImporter.MaterializedImport
            do {
                materialized = try plan.materializeAttachments()
            } catch {
                return (
                    (
                        plan.result,
                        ImportSummary(
                            mode: mode,
                            groupsCreated: [],
                            groupsUpdated: [],
                            snippetsAdded: 0,
                            snippetsUpdated: 0,
                            snippetsUnchanged: 0,
                            outcome: .failed("attachmentCommitFailed")
                        )
                    ),
                    nil
                )
            }

            let imported = importGroupsSerialized(
                materialized.result.groups,
                mode: mode,
                groupCapabilities: plan.groupCapabilities
            )
            let summary = imported.summary
            guard summary.outcome.didSave else {
                materialized.rollbackAll()
                return ((materialized.result, summary), imported.notify)
            }

            // `.skipConflicts` can deliberately decline an incoming image snippet.
            // Remove only files created by this promotion that the committed library
            // does not reference; never run a broad orphan sweep here.
            materialized.removeUnreferenced(from: loadGroups())
            return ((materialized.result, summary), imported.notify)
        }
    }

    // MARK: - Starter Packs

    /// Returns the installed `SnippetGroup` matching `packID`, if present.
    public func installedStarterPackGroup(id packID: String) -> SnippetGroup? {
        loadGroups().first { $0.starterPackID == packID }
    }

    /// Returns the set of `starterPackID` values currently installed in the library.
    public func installedStarterPackIDs() -> Set<String> {
        Set(loadGroups().compactMap(\.starterPackID))
    }

    /// Loads a curated starter pack through `DevTypeJSONImporter` and merges it into the library.
    /// Re-installing updates the existing `starterPackID` group in place without duplicating groups
    /// or snippets.
    @discardableResult
    public func installStarterPack(
        _ descriptor: StarterPackDescriptor,
        mode: ImportMode = .merge,
        bundle: Bundle = .module
    ) throws -> ImportSummary {
        let groups = try StarterPackCatalog.loadGroups(for: descriptor, bundle: bundle)
        return importGroups(groups, mode: mode)
    }

    /// Toggles the `enabled` state of an installed starter pack group.
    @discardableResult
    public func setStarterPackEnabled(_ enabled: Bool, packID: String) -> SaveOutcome {
        withRMWLock {
            var current = loadGroups()
            guard let idx = current.firstIndex(where: { $0.starterPackID == packID }) else {
                return (.saved, nil)
            }
            guard current[idx].enabled != enabled else {
                return (.saved, nil)
            }
            current[idx].enabled = enabled
            let commit = commitGroupsSerialized(current, safetyKind: nil, bypassLatch: false)
            return (commit.write.outcome, commit.notify)
        }
    }

    /// Cleanly removes the `SnippetGroup` installed for `packID`.
    @discardableResult
    public func uninstallStarterPack(id packID: String) -> SaveOutcome {
        withRMWLock {
            var current = loadGroups()
            let before = current.count
            current.removeAll { $0.starterPackID == packID }
            guard current.count != before else {
                return (.saved, nil)
            }
            let commit = commitGroupsSerialized(current, safetyKind: nil, bypassLatch: false)
            return (commit.write.outcome, commit.notify)
        }
    }
}
