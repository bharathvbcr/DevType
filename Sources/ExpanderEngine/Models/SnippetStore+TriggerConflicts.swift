import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - Trigger hygiene (§1.9)

    /// §1.9: **non-destructive**. This used to silently drop empty-trigger and
    /// duplicate-trigger snippets on every save *and* every load, so duplicating a
    /// snippet and editing the body before the trigger lost the snippet at the next
    /// save. Problems are now reported through `triggerConflicts()` instead.
    public static func sanitize(_ snippets: [SnippetModel]) -> [SnippetModel] {
        snippets
    }

    public static func sanitizeGroups(_ groups: [SnippetGroup]) -> [SnippetGroup] {
        SnippetDocument(groups: groups).transactionGroups
    }

    /// User preference: report trigger conflicts (duplicates, shadowing, empty triggers) in the
    /// editor and library health UI. On by default; the menu bar exposes the switch.
    ///
    /// Only the *reporting* is optional. The matcher's behaviour with colliding triggers is
    /// unchanged either way — turning this off means "stop warning me", not "make `:Hi` and
    /// `:hi` both fire".
    public static let conflictDetectionDisabledDefaultsKey = "devtype.conflictDetection.disabled"

    public static var isConflictDetectionEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: conflictDetectionDisabledDefaultsKey) }
        set { UserDefaults.standard.set(!newValue, forKey: conflictDetectionDisabledDefaultsKey) }
    }

    /// §1.9: triggers the matcher will shadow, plus unusable (empty) triggers.
    ///
    /// Empty when the user has switched conflict detection off — every reporting surface
    /// (editor validation, library health) goes through here or checks the flag itself, so one
    /// switch silences all of them. `triggerConflicts(in:)` stays ungated: it is the pure
    /// detector, and callers that need the truth regardless of preference (tests, internals)
    /// use it directly.
    public func triggerConflicts() -> [TriggerConflict] {
        guard Self.isConflictDetectionEnabled else { return [] }
        return Self.triggerConflicts(in: loadGroups())
    }

    /// Resolves one conflict entry against the latest in-process library snapshot.
    ///
    /// This owns the complete read-modify-write under `rmwLock`. Passing the groups rendered by
    /// the sheet back to `saveGroups` would overwrite edits that landed while the user was
    /// reading or confirming the conflict. The UUID is resolved only after acquiring the lock,
    /// and cache/listener changes still happen only through `saveGroupsSerialized` after a real
    /// disk write.
    public func resolveTriggerConflict(
        snippetID: UUID,
        action: TriggerConflictResolutionAction
    ) -> TriggerConflictResolutionOutcome {
        resolveTriggerConflict(action: action) { groups in
            var matches: [(group: Int, snippet: Int)] = []
            for groupIndex in groups.indices {
                for snippetIndex in groups[groupIndex].snippets.indices
                where groups[groupIndex].snippets[snippetIndex].id == snippetID {
                    matches.append((groupIndex, snippetIndex))
                }
            }
            // UUID-only callers remain idempotent for a well-formed library, but must fail closed
            // when malformed input makes that UUID name more than one physical entry.
            return matches.count == 1 ? matches[0] : nil
        }
    }

    /// Resolves the exact occurrence rendered by the conflict sheet. Unlike the compatibility
    /// UUID-only entry point, this can safely address non-identical duplicate UUIDs. Any moved,
    /// reordered, edited, or indistinguishable duplicate is a stale/ambiguous target and is refused.
    public func resolveTriggerConflict(
        target: TriggerConflictTarget,
        action: TriggerConflictResolutionAction
    ) -> TriggerConflictResolutionOutcome {
        resolveTriggerConflict(action: action) { groups in
            guard target.occurrence >= 0 else { return nil }
            var matches: [(group: Int, snippet: Int)] = []

            for groupIndex in groups.indices where groups[groupIndex].id == target.groupID {
                let sameID = groups[groupIndex].snippets.indices.filter {
                    groups[groupIndex].snippets[$0].id == target.snippetID
                }
                guard sameID.indices.contains(target.occurrence) else { continue }
                let snippetIndex = sameID[target.occurrence]
                let candidate = groups[groupIndex].snippets[snippetIndex]
                guard Self.matchesRenderedConflictTarget(
                    candidate,
                    rendered: target.renderedSnippet,
                    action: action
                ) else { continue }

                // Two byte-for-byte-equivalent duplicate identities cannot be distinguished by a
                // stale UI row even with an ordinal; reject rather than guessing which one moved.
                let indistinguishable = sameID.filter {
                    Self.matchesRenderedConflictTarget(
                        groups[groupIndex].snippets[$0],
                        rendered: target.renderedSnippet,
                        action: action
                    )
                }
                guard indistinguishable.count == 1 else { continue }
                matches.append((groupIndex, snippetIndex))
            }
            return matches.count == 1 ? matches[0] : nil
        }
    }

    /// Asynchronous counterpart to `resolveTriggerConflict(target:action:)`. Runs on
    /// `mutationQueue` and delivers store listeners and `completion` on the main thread.
    public func resolveTriggerConflictAsync(
        target: TriggerConflictTarget,
        action: TriggerConflictResolutionAction,
        completion: ((TriggerConflictResolutionOutcome) -> Void)? = nil
    ) {
        mutationQueue.async { [weak self] in
            guard let self else { return }
            let outcome = self.resolveTriggerConflict(target: target, action: action)
            if let completion {
                DispatchQueue.main.async {
                    completion(outcome)
                }
            }
        }
    }

    private func resolveTriggerConflict(
        action: TriggerConflictResolutionAction,
        locate: ([SnippetGroup]) -> (group: Int, snippet: Int)?
    ) -> TriggerConflictResolutionOutcome {
        withRMWLock {
            lock.lock()
            var groups = _cachedGroups ?? loadGroupsUnlocked()
            lock.unlock()

            guard let location = locate(groups) else { return (.targetUnavailable, nil) }

            switch action {
            case .disable:
                // The requested state already holds. Avoid a needless whole-library write while
                // still reporting success: the stale conflict is resolved and a reload will remove it.
                if !groups[location.group].snippets[location.snippet].enabled {
                    return (.persisted, nil)
                }
                groups[location.group].snippets[location.snippet].enabled = false
            case .delete:
                groups[location.group].snippets.remove(at: location.snippet)
            case .renameTrigger(let newTrigger):
                let trimmed = newTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    return (.refused(.failed(LocalizationManager.shared.s("editor.error.emptyTrigger"))), nil)
                }
                guard trimmed.count <= AbbreviationMatcher.matchableTriggerLimit else {
                    return (.refused(.failed(
                        LocalizationManager.shared.s("editor.error.tooLong", AbbreviationMatcher.matchableTriggerLimit)
                    )), nil)
                }
                if groups[location.group].snippets[location.snippet].triggerKeyword == trimmed {
                    return (.persisted, nil)
                }
                groups[location.group].snippets[location.snippet].triggerKeyword = trimmed
            }

            let commit = saveGroupsSerialized(groups)
            let result: TriggerConflictResolutionOutcome = commit.write.outcome.didSave
                ? .persisted
                : .refused(commit.write.outcome)
            return (result, commit.notify)
        }
    }

    private static func matchesRenderedConflictTarget(
        _ candidate: SnippetModel,
        rendered: SnippetModel,
        action: TriggerConflictResolutionAction
    ) -> Bool {
        var candidate = candidate
        var rendered = rendered
        if action == .disable {
            // Another surface may already have converged on the requested disabled state. Enabled
            // is therefore the one mutable bit excluded from this action's stale-row fingerprint.
            candidate.enabled = false
            rendered.enabled = false
        }
        return candidate == rendered
    }

    /// §1.9: case folding matches `AbbreviationMatcher` — case-sensitive snippets
    /// key on the exact trigger, case-insensitive ones on `lowercased()` — so the
    /// store and the matcher agree about what collides.
    public static func triggerConflicts(in groups: [SnippetGroup]) -> [TriggerConflict] {
        struct Entry {
            let id: UUID
            let groupName: String
            let trigger: String
            let caseSensitive: Bool
            /// True when `AbbreviationMatcher` fires this trigger the moment it appears at the
            /// buffer suffix, with no terminator. Mirrors match rules (1) and (2): a
            /// punctuation-started trigger fires immediately **regardless** of
            /// `requireWordBoundary`, and any trigger with the flag off fires immediately too.
            /// Only these can shadow a longer trigger.
            let firesWithoutTerminator: Bool
            let scope: EffectiveAppScope
        }

        let tree = SnippetGroupTree(groups: groups)
        var empties: [Entry] = []
        var byFolded: [String: [Entry]] = [:]
        var all: [Entry] = []

        for group in groups where group.enabled {
            for snippet in group.snippets {
                // A secret never reaches the matcher (`EventTapEngine.snippets` filters it), so it
                // can neither shadow another trigger nor be shadowed, and an empty trigger on one
                // is intentional rather than a mistake to report. Including them here produced
                // conflicts the user could not act on and warnings about triggers that do nothing.
                // Disabled snippets and snippets in disabled groups are equally absent from the
                // matcher. Reporting either made the resolver's Disable action appear to work
                // while the same duplicate/case/empty warning immediately returned.
                guard snippet.enabled, snippet.isTypedTriggerExpandable else { continue }
                guard let scope = Self.effectiveScope(of: snippet, in: group) else { continue }
                let trigger = tree.effectiveTrigger(for: snippet, in: group.id)
                var effectiveSnippet = snippet
                effectiveSnippet.triggerKeyword = trigger
                let resolvedMode = effectiveSnippet.resolvedDelimiterMode(in: group)
                let entry = Entry(
                    id: snippet.id,
                    groupName: group.name,
                    trigger: trigger,
                    caseSensitive: snippet.isCaseSensitive,
                    firesWithoutTerminator: resolvedMode == .immediate,
                    scope: scope
                )
                if trigger.isEmpty {
                    empties.append(entry)
                } else if !snippet.isRegexTrigger {
                    byFolded[trigger.lowercased(), default: []].append(entry)
                    all.append(entry)
                }
            }
        }

        var out: [TriggerConflict] = []
        if !empties.isEmpty {
            out.append(TriggerConflict(
                kind: .emptyTrigger,
                trigger: "",
                snippetIDs: empties.map(\.id),
                groupNames: empties.map(\.groupName)
            ))
        }

        for (folded, entries) in byFolded where entries.count > 1 {
            let sensitive = entries.filter(\.caseSensitive)
            let insensitive = entries.filter { !$0.caseSensitive }

            // Identical spellings among case-sensitive snippets with overlapping app scopes.
            var byExact: [String: [Entry]] = [:]
            for entry in sensitive { byExact[entry.trigger, default: []].append(entry) }
            for (spelling, dupes) in byExact where dupes.count > 1 {
                let conflicting = dupes.enumerated().compactMap { index, entry -> Entry? in
                    dupes.enumerated().contains { otherIndex, other in
                        otherIndex != index && entry.scope.overlaps(other.scope)
                    } ? entry : nil
                }
                if conflicting.count > 1 {
                    out.append(TriggerConflict(
                        kind: .duplicateTrigger,
                        trigger: spelling,
                        snippetIDs: conflicting.map(\.id),
                        groupNames: conflicting.map(\.groupName)
                    ))
                }
            }

            // Several case-insensitive snippets fold to one key with overlapping app scopes.
            if insensitive.count > 1 {
                let conflicting = insensitive.enumerated().compactMap { index, entry -> Entry? in
                    insensitive.enumerated().contains { otherIndex, other in
                        otherIndex != index && entry.scope.overlaps(other.scope)
                    } ? entry : nil
                }
                if conflicting.count > 1 {
                    out.append(TriggerConflict(
                        kind: .duplicateTrigger,
                        trigger: folded,
                        snippetIDs: conflicting.map(\.id),
                        groupNames: conflicting.map(\.groupName)
                    ))
                }
            }

            // Mixed: the case-sensitive entry wins for its exact spelling only where scopes overlap.
            if !insensitive.isEmpty && !sensitive.isEmpty {
                let overlapping = entries.filter { entry in
                    if entry.caseSensitive {
                        return insensitive.contains { entry.scope.overlaps($0.scope) }
                    } else {
                        return sensitive.contains { entry.scope.overlaps($0.scope) }
                    }
                }
                if overlapping.contains(where: \.caseSensitive),
                   overlapping.contains(where: { !$0.caseSensitive }) {
                    out.append(TriggerConflict(
                        kind: .caseShadow,
                        trigger: folded,
                        snippetIDs: overlapping.map(\.id),
                        groupNames: overlapping.map(\.groupName)
                    ))
                }
            }
        }

        // Prefix shadowing: a trigger that fires without a terminator makes every longer
        // trigger starting with it unreachable, because the short one fires on the keystroke
        // that completes it — the user never gets to type the rest.
        //
        // This is invisible without the check: both snippets look fine individually, the
        // longer one simply never fires. Note it is asymmetric — only the *shorter* trigger's
        // firing rule matters, since the longer one is never reached.
        //
        // Two scans, same index order as `all`. `verbatimKeys` is the matcher key
        // (case-sensitive verbatim, case-insensitive lowercased). `allLower` is every trigger
        // passed through `String.lowercased()` only — no combining-mark strip, and İ (U+0130)
        // is not rewritten to ASCII i. One all-lowercased scan would make case-sensitive
        // `` `SLM `` a prefix of case-sensitive `` `slmabout ``. `String.hasPrefix` is
        // case-sensitive, so the folded scan is what sees `` `sig `` against `` `Signature ``.
        // Equal folded keys are not strict extensions; `` `sig `` / `` `Sig `` stay a case
        // shadow from the loop above. See `TriggerPrefixScan`.
        let verbatimKeys = all.map { $0.caseSensitive ? $0.trigger : $0.trigger.lowercased() }
        let allLower = all.map { $0.trigger.lowercased() }
        let verbatimScan = TriggerPrefixScan(foldedKeys: verbatimKeys)
        let foldedScan = TriggerPrefixScan(foldedKeys: allLower)
        for (index, shadower) in all.enumerated() where shadower.firesWithoutTerminator {
            var seen = Set<Int>()
            var shadowed: [Entry] = []
            func collect(_ other: Int) {
                // A duplicate UUID names the same snippet twice; the old scan skipped those by
                // identity and this must keep doing so. The same victim can also arrive from
                // both scans.
                guard all[other].id != shadower.id else { return }
                guard shadower.scope.overlaps(all[other].scope) else { return }
                guard seen.insert(other).inserted else { return }
                shadowed.append(all[other])
            }
            if shadower.caseSensitive {
                verbatimScan.forEachStrictExtension(of: index, collect)
                foldedScan.forEachStrictExtension(of: index) { other in
                    // A case-sensitive other is not taken from the folded scan, so
                    // `` `SLM `` does not shadow `` `slmabout ``.
                    guard !all[other].caseSensitive else { return }
                    collect(other)
                }
            } else {
                foldedScan.forEachStrictExtension(of: index, collect)
            }
            guard !shadowed.isEmpty else { continue }
            let ordered = shadowed.sorted { $0.trigger < $1.trigger }
            out.append(TriggerConflict(
                kind: .prefixShadow,
                trigger: shadower.trigger,
                snippetIDs: [shadower.id] + ordered.map(\.id),
                groupNames: [shadower.groupName] + ordered.map(\.groupName),
                blockedTriggers: ordered.map(\.trigger)
            ))
        }

        return out.sorted { lhs, rhs in
            if lhs.trigger != rhs.trigger { return lhs.trigger < rhs.trigger }
            let l = lhs.snippetIDs.first?.uuidString ?? ""
            let r = rhs.snippetIDs.first?.uuidString ?? ""
            return l < r
        }
    }

    /// Evaluates trigger conflicts for a single `candidate` against enabled, typed-trigger-expandable
    /// snippets in `groups` without copying groups or indexing unrelated snippets.
    ///
    /// Preserves the exact case-folding, immediate-firing, priority (`.emptyTrigger`,
    /// `.duplicateTrigger`, `.caseShadow`, `.prefixShadow`), and lexicographic/UUID tie-breaking
    /// semantics of `triggerConflicts(in:)` filtered to `candidate.id`, in O(N) time.
    ///
    /// Like `triggerConflicts(in:)`, this is a pure detector and does not consult
    /// `isConflictDetectionEnabled`.
    public static func triggerConflict(
        for candidate: SnippetModel,
        excludingID: UUID? = nil,
        in groups: [SnippetGroup],
        groupID: UUID? = nil
    ) -> TriggerConflict? {
        guard candidate.enabled, candidate.isTypedTriggerExpandable else { return nil }

        // The group the candidate would live in decides its inherited `ExpansionPolicy` and
        // composed group affixes. An explicit target that is disabled keeps the candidate out of
        // the matcher altogether, exactly as `triggerConflicts(in:)` skips disabled groups.
        let tree = SnippetGroupTree(groups: groups)
        let targetGroup = groupID.flatMap { id in groups.first { $0.id == id } }
        if let targetGroup, !targetGroup.enabled { return nil }
        let candidateGroup = targetGroup ?? groups.first(where: \.enabled) ?? groups.first
        let candidateGroupName = candidateGroup?.name ?? SnippetDocument.defaultGroupName
        let candidateTrigger = candidateGroup.map {
            tree.effectiveTrigger(for: candidate, in: $0.id)
        } ?? candidate.triggerKeyword

        if candidateTrigger.isEmpty {
            var emptyIDs: [UUID] = []
            var emptyGroups: [String] = []
            for group in groups where group.enabled {
                for snippet in group.snippets {
                    guard snippet.enabled, snippet.isTypedTriggerExpandable else { continue }
                    if let excludingID, snippet.id == excludingID { continue }
                    guard snippet.id != candidate.id else { continue }
                    if snippet.triggerKeyword.isEmpty {
                        emptyIDs.append(snippet.id)
                        emptyGroups.append(group.name)
                    }
                }
            }
            emptyIDs.append(candidate.id)
            emptyGroups.append(candidateGroupName)
            return TriggerConflict(
                kind: .emptyTrigger,
                trigger: "",
                snippetIDs: emptyIDs,
                groupNames: emptyGroups
            )
        }

        struct CandidateRef {
            let id: UUID
            let groupName: String
            let trigger: String
            let lower: String
            let caseSensitive: Bool
            let scope: EffectiveAppScope
        }

        guard let candidateScope = Self.effectiveScope(of: candidate, in: candidateGroup) else {
            return nil
        }

        let candidateLower = candidateTrigger.lowercased()
        var effectiveCandidate = candidate
        effectiveCandidate.triggerKeyword = candidateTrigger
        let candidateFiresWithoutTerminator = effectiveCandidate.resolvedDelimiterMode(in: candidateGroup) == .immediate

        var duplicateIDs: [UUID] = []
        var duplicateGroups: [String] = []
        var sameFoldedIDs: [UUID] = []
        var sameFoldedGroups: [String] = []
        var hasOppositeCaseInFolded = false
        var shadowedByCandidate: [CandidateRef] = []
        var bestExistingShadower: CandidateRef?

        for group in groups where group.enabled {
            for snippet in group.snippets {
                guard snippet.enabled, snippet.isTypedTriggerExpandable else { continue }
                if let excludingID, snippet.id == excludingID { continue }
                guard snippet.id != candidate.id else { continue }
                guard snippet.isRegexTrigger == candidate.isRegexTrigger else { continue }
                guard let existingScope = Self.effectiveScope(of: snippet, in: group),
                      candidateScope.overlaps(existingScope) else { continue }

                let trigger = tree.effectiveTrigger(for: snippet, in: group.id)
                guard !trigger.isEmpty else { continue }
                let lower = trigger.lowercased()

                if lower == candidateLower {
                    sameFoldedIDs.append(snippet.id)
                    sameFoldedGroups.append(group.name)
                    if snippet.isCaseSensitive == candidate.isCaseSensitive {
                        if !candidate.isCaseSensitive || trigger == candidateTrigger {
                            duplicateIDs.append(snippet.id)
                            duplicateGroups.append(group.name)
                        }
                    } else {
                        hasOppositeCaseInFolded = true
                    }
                    // Equal folded keys are never strict extensions of each other.
                    continue
                }

                // Regex triggers do not participate in literal prefix-shadowing.
                guard !candidate.isRegexTrigger else { continue }

                // Only track prefix shadows while no higher-priority conflict has been found.
                guard duplicateIDs.isEmpty, !hasOppositeCaseInFolded else { continue }

                if candidateFiresWithoutTerminator,
                   Self.prefixShadows(
                       shadowerTrigger: candidateTrigger,
                       shadowerLower: candidateLower,
                       shadowerCaseSensitive: candidate.isCaseSensitive,
                       victimTrigger: trigger,
                       victimLower: lower,
                       victimCaseSensitive: snippet.isCaseSensitive
                   ) {
                    shadowedByCandidate.append(CandidateRef(
                        id: snippet.id,
                        groupName: group.name,
                        trigger: trigger,
                        lower: lower,
                        caseSensitive: snippet.isCaseSensitive,
                        scope: existingScope
                    ))
                }

                var effectiveSnippet = snippet
                effectiveSnippet.triggerKeyword = trigger
                let existingFiresWithoutTerminator = effectiveSnippet.resolvedDelimiterMode(in: group) == .immediate
                if existingFiresWithoutTerminator,
                   Self.prefixShadows(
                       shadowerTrigger: trigger,
                       shadowerLower: lower,
                       shadowerCaseSensitive: snippet.isCaseSensitive,
                       victimTrigger: candidateTrigger,
                       victimLower: candidateLower,
                       victimCaseSensitive: candidate.isCaseSensitive
                   ) {
                    let isBetter: Bool
                    if let current = bestExistingShadower {
                        if trigger != current.trigger {
                            isBetter = trigger < current.trigger
                        } else {
                            isBetter = snippet.id.uuidString < current.id.uuidString
                        }
                    } else {
                        isBetter = true
                    }
                    if isBetter {
                        bestExistingShadower = CandidateRef(
                            id: snippet.id,
                            groupName: group.name,
                            trigger: trigger,
                            lower: lower,
                            caseSensitive: snippet.isCaseSensitive,
                            scope: existingScope
                        )
                    }
                }
            }
        }

        if !duplicateIDs.isEmpty {
            duplicateIDs.append(candidate.id)
            duplicateGroups.append(candidateGroupName)
            return TriggerConflict(
                kind: .duplicateTrigger,
                trigger: candidate.isCaseSensitive ? candidateTrigger : candidateLower,
                snippetIDs: duplicateIDs,
                groupNames: duplicateGroups
            )
        }

        if hasOppositeCaseInFolded {
            sameFoldedIDs.append(candidate.id)
            sameFoldedGroups.append(candidateGroupName)
            return TriggerConflict(
                kind: .caseShadow,
                trigger: candidateLower,
                snippetIDs: sameFoldedIDs,
                groupNames: sameFoldedGroups
            )
        }

        let candidateShadowsOthers = !shadowedByCandidate.isEmpty
        let useCandidateAsShadower: Bool
        if let existing = bestExistingShadower, candidateShadowsOthers {
            if candidateTrigger != existing.trigger {
                useCandidateAsShadower = candidateTrigger < existing.trigger
            } else {
                useCandidateAsShadower = candidate.id.uuidString < existing.id.uuidString
            }
        } else {
            useCandidateAsShadower = candidateShadowsOthers
        }

        if useCandidateAsShadower {
            let ordered = shadowedByCandidate.sorted { $0.trigger < $1.trigger }
            return TriggerConflict(
                kind: .prefixShadow,
                trigger: candidateTrigger,
                snippetIDs: [candidate.id] + ordered.map(\.id),
                groupNames: [candidateGroupName] + ordered.map(\.groupName),
                blockedTriggers: ordered.map(\.trigger)
            )
        }

        if let shadower = bestExistingShadower {
            var blocked: [(id: UUID, groupName: String, trigger: String)] = []
            for group in groups where group.enabled {
                for snippet in group.snippets {
                    guard snippet.enabled, snippet.isTypedTriggerExpandable else { continue }
                    if let excludingID, snippet.id == excludingID { continue }
                    guard snippet.id != candidate.id, snippet.id != shadower.id else { continue }
                    guard let existingScope = Self.effectiveScope(of: snippet, in: group),
                          shadower.scope.overlaps(existingScope) else { continue }
                    let trigger = snippet.triggerKeyword
                    guard !trigger.isEmpty else { continue }
                    let lower = trigger.lowercased()
                    if Self.prefixShadows(
                        shadowerTrigger: shadower.trigger,
                        shadowerLower: shadower.lower,
                        shadowerCaseSensitive: shadower.caseSensitive,
                        victimTrigger: trigger,
                        victimLower: lower,
                        victimCaseSensitive: snippet.isCaseSensitive
                    ) {
                        blocked.append((id: snippet.id, groupName: group.name, trigger: trigger))
                    }
                }
            }
            blocked.append((id: candidate.id, groupName: candidateGroupName, trigger: candidateTrigger))
            let ordered = blocked.sorted { $0.trigger < $1.trigger }
            return TriggerConflict(
                kind: .prefixShadow,
                trigger: shadower.trigger,
                snippetIDs: [shadower.id] + ordered.map(\.id),
                groupNames: [shadower.groupName] + ordered.map(\.groupName),
                blockedTriggers: ordered.map(\.trigger)
            )
        }

        return nil
    }

    /// Computes the folded effective app scope of `snippet` inside `group`, returning `nil` if
    /// contradictory group + snippet app limits make the snippet unreachable everywhere.
    private static func effectiveScope(of snippet: SnippetModel, in group: SnippetGroup?) -> EffectiveAppScope? {
        var copy = snippet
        if let group {
            foldGroupScope(of: group, into: &copy)
        }
        guard copy.enabled else { return nil }
        let scope = EffectiveAppScope(scoped: copy)
        return scope.isEmpty ? nil : scope
    }

    private static func prefixShadows(
        shadowerTrigger: String,
        shadowerLower: String,
        shadowerCaseSensitive: Bool,
        victimTrigger: String,
        victimLower: String,
        victimCaseSensitive: Bool
    ) -> Bool {
        if shadowerCaseSensitive {
            let victimVerbatim = victimCaseSensitive ? victimTrigger : victimLower
            if victimVerbatim != shadowerTrigger && victimVerbatim.hasPrefix(shadowerTrigger) {
                return true
            }
            return !victimCaseSensitive
                && victimLower != shadowerLower
                && victimLower.hasPrefix(shadowerLower)
        } else {
            return victimLower != shadowerLower && victimLower.hasPrefix(shadowerLower)
        }
    }
}
