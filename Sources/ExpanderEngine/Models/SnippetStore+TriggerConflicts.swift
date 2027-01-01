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
            let primaryGroups = _cachedGroups ?? loadGroupsUnlocked()
            lock.unlock()
            let mountedGroups = Self.secondaryGroups(
                mountCoordinator: _mountCoordinator,
                subscriptionManager: _remoteSubscriptionManager
            )
            var groups = primaryGroups + mountedGroups

            guard let location = locate(groups) else { return (.targetUnavailable, nil) }

            let targetOrigin = groups[location.group].mountOrigin
            if let origin = targetOrigin, origin.isReadOnly {
                return (
                    .refused(.failed(LocalizationManager.shared.s(
                        "mount.error.readOnly",
                        origin.mountDisplayName
                    ))),
                    nil
                )
            }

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
            case .rename(let slot, let newTrigger):
                let trimmed = newTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
                if case .alias = slot, trimmed.isEmpty {
                    return (.refused(.failed(LocalizationManager.shared.s("editor.error.emptyTrigger"))), nil)
                }
                if !trimmed.isEmpty {
                    let groupID = groups[location.group].id
                    let tree = SnippetGroupTree(groups: groups)
                    var lengthProbe = groups[location.group].snippets[location.snippet]
                    lengthProbe.triggerKeyword = trimmed
                    let effective = tree.effectiveTrigger(for: lengthProbe, in: groupID)
                    guard effective.count <= AbbreviationMatcher.matchableTriggerLimit else {
                        return (.refused(.failed(
                            LocalizationManager.shared.s(
                                "editor.error.tooLong",
                                AbbreviationMatcher.matchableTriggerLimit
                            )
                        )), nil)
                    }
                }
                switch slot {
                case .primary:
                    var snippet = groups[location.group].snippets[location.snippet]
                    let isAlreadyCleanEmpty = trimmed.isEmpty
                        && snippet.invocationMode == .searchOnly
                        && !snippet.isRegexTrigger
                        && !snippet.isParameterizedTrigger
                        && snippet.triggerAliases.isEmpty
                    if snippet.triggerKeyword == trimmed && (!trimmed.isEmpty || isAlreadyCleanEmpty) {
                        return (.persisted, nil)
                    }
                    snippet.triggerKeyword = trimmed
                    if trimmed.isEmpty {
                        snippet.invocationMode = .searchOnly
                        snippet.isRegexTrigger = false
                        snippet.isParameterizedTrigger = false
                        snippet.triggerAliases = []
                    }
                    groups[location.group].snippets[location.snippet] = snippet
                case .alias(let raw):
                    guard let aliasIndex = groups[location.group].snippets[location.snippet]
                        .triggerAliases.firstIndex(of: raw) else {
                        return (.targetUnavailable, nil)
                    }
                    if groups[location.group].snippets[location.snippet].triggerAliases[aliasIndex] == trimmed {
                        return (.persisted, nil)
                    }
                    groups[location.group].snippets[location.snippet].triggerAliases[aliasIndex] = trimmed
                }
            case .removeAlias(let raw):
                guard let aliasIndex = groups[location.group].snippets[location.snippet]
                    .triggerAliases.firstIndex(of: raw) else {
                    return (.targetUnavailable, nil)
                }
                groups[location.group].snippets[location.snippet].triggerAliases.remove(at: aliasIndex)
            }

            if let origin = targetOrigin {
                guard let coordinator = _mountCoordinator,
                      let entry = coordinator.mountEntry(for: origin.mountID),
                      let mountStore = entry.store else {
                    return (
                        .refused(.failed(LocalizationManager.shared.s(
                            "mount.error.unavailable",
                            origin.mountDisplayName
                        ))),
                        nil
                    )
                }
                let updatedMountGroups = groups.filter { $0.mountID == origin.mountID }
                let outcome = mountStore.saveGroups(updatedMountGroups)
                return (outcome.didSave ? .persisted : .refused(outcome), nil)
            }

            let updatedPrimary = groups.filter { $0.mountOrigin == nil }
            let commit = saveGroupsSerialized(updatedPrimary)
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
            let instanceIndex: Int
            let groupName: String
            let trigger: String
            let slot: TriggerSlot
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
        var nextInstanceIndex = 0

        for group in groups {
            guard let rules = tree.resolvedRules(for: group.id), rules.effectiveEnabled else { continue }
            for snippet in group.snippets {
                // Secrets and `.searchOnly` snippets never reach the matcher (`EventTapEngine.snippets`
                // filters on `isTypedTriggerExpandable`), so they can neither shadow another trigger
                // nor be shadowed, and an empty or dormant trigger on one is intentional rather than
                // a mistake to report. Typed-mode snippets with an empty trigger still enter below so
                // accidental blank triggers surface as `.emptyTrigger`.
                guard snippet.enabled,
                      snippet.isTypedTriggerExpandable
                          || (!snippet.isSecret && snippet.invocationMode != .searchOnly && snippet.triggerKeyword.isEmpty) else {
                    continue
                }
                guard let scope = Self.effectiveScope(of: snippet, rules: rules) else { continue }
                let instanceIndex = nextInstanceIndex
                nextInstanceIndex += 1

                let effectiveCaseSensitive = snippet.resolvedCaseMode(groupCaseMode: rules.effectiveCaseMode).isCaseSensitive
                let primaryTrigger = tree.effectiveTrigger(for: snippet, in: group.id)
                if primaryTrigger.isEmpty {
                    let resolvedMode = snippet.resolvedDelimiterMode(
                        forTrigger: primaryTrigger,
                        policy: rules.effectiveExpansionPolicy
                    )
                    empties.append(Entry(
                        id: snippet.id,
                        instanceIndex: instanceIndex,
                        groupName: group.name,
                        trigger: primaryTrigger,
                        slot: .primary,
                        caseSensitive: effectiveCaseSensitive,
                        firesWithoutTerminator: resolvedMode == .immediate,
                        scope: scope
                    ))
                } else if !snippet.isRegexTrigger {
                    let triggers = Self.conflictTriggers(for: snippet, in: group.id, tree: tree)
                    for (trigger, slot) in triggers {
                        let resolvedMode = snippet.resolvedDelimiterMode(
                            forTrigger: trigger,
                            policy: rules.effectiveExpansionPolicy
                        )
                        let entry = Entry(
                            id: snippet.id,
                            instanceIndex: instanceIndex,
                            groupName: group.name,
                            trigger: trigger,
                            slot: slot,
                            caseSensitive: effectiveCaseSensitive,
                            firesWithoutTerminator: resolvedMode == .immediate,
                            scope: scope
                        )
                        byFolded[trigger.lowercased(), default: []].append(entry)
                        all.append(entry)
                    }
                }
            }
        }

        var out: [TriggerConflict] = []
        if !empties.isEmpty {
            out.append(TriggerConflict(
                kind: .emptyTrigger,
                trigger: "",
                snippetIDs: empties.map(\.id),
                groupNames: empties.map(\.groupName),
                triggerSlots: empties.map(\.slot)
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
                        groupNames: conflicting.map(\.groupName),
                        triggerSlots: conflicting.map(\.slot)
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
                        groupNames: conflicting.map(\.groupName),
                        triggerSlots: conflicting.map(\.slot)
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
                        groupNames: overlapping.map(\.groupName),
                        triggerSlots: overlapping.map(\.slot)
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
                // A duplicate UUID on two separate snippet records names the same snippet twice;
                // keep skipping those by identity while still catching sibling trigger aliases
                // belonging to the same snippet instance.
                guard all[other].instanceIndex == shadower.instanceIndex || all[other].id != shadower.id else {
                    return
                }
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
                blockedTriggers: ordered.map(\.trigger),
                triggerSlots: [shadower.slot] + ordered.map(\.slot)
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
        guard candidate.enabled,
              candidate.isTypedTriggerExpandable
                  || (!candidate.isSecret && candidate.invocationMode != .searchOnly && candidate.triggerKeyword.isEmpty) else {
            return nil
        }

        // The group the candidate would live in decides its inherited `ExpansionPolicy` and
        // composed group affixes. An explicit target that is disabled keeps the candidate out of
        // the matcher altogether, exactly as `triggerConflicts(in:)` skips disabled groups.
        let tree = SnippetGroupTree(groups: groups)
        let targetGroup = groupID.flatMap { id in groups.first { $0.id == id } }
        if let targetGroup, !(tree.resolvedRules(for: targetGroup.id)?.effectiveEnabled ?? targetGroup.enabled) {
            return nil
        }
        let candidateGroup = targetGroup
            ?? groups.first(where: { tree.resolvedRules(for: $0.id)?.effectiveEnabled ?? $0.enabled })
            ?? groups.first
        let candidateRules = candidateGroup.flatMap { tree.resolvedRules(for: $0.id) }
        let candidateGroupName = candidateGroup?.name ?? SnippetDocument.defaultGroupName
        let candidateTrigger = candidateGroup.map {
            tree.effectiveTrigger(for: candidate, in: $0.id)
        } ?? candidate.triggerKeyword

        guard let candidateScope = Self.effectiveScope(of: candidate, rules: candidateRules) else {
            return nil
        }

        if candidateTrigger.isEmpty {
            var emptyIDs: [UUID] = []
            var emptyGroups: [String] = []
            for group in groups {
                guard let rules = tree.resolvedRules(for: group.id), rules.effectiveEnabled else { continue }
                for snippet in group.snippets {
                    guard snippet.enabled,
                          snippet.isTypedTriggerExpandable
                              || (!snippet.isSecret && snippet.invocationMode != .searchOnly && snippet.triggerKeyword.isEmpty) else {
                        continue
                    }
                    if let excludingID, snippet.id == excludingID { continue }
                    guard snippet.id != candidate.id else { continue }
                    guard Self.effectiveScope(of: snippet, rules: rules) != nil else { continue }
                    if tree.effectiveTrigger(for: snippet, in: group.id).isEmpty {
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
                groupNames: emptyGroups,
                triggerSlots: Array(repeating: .primary, count: emptyIDs.count)
            )
        }

        struct CandidateRef {
            let id: UUID
            let groupName: String
            let trigger: String
            let slot: TriggerSlot
            let lower: String
            let caseSensitive: Bool
            let firesWithoutTerminator: Bool
            let scope: EffectiveAppScope
        }

        let candidateCaseSensitive = candidate.resolvedCaseMode(
            groupCaseMode: candidateRules?.effectiveCaseMode
        ).isCaseSensitive
        let candidateTriggers: [CandidateRef] = {
            let rawList: [(trigger: String, slot: TriggerSlot)] = candidateGroup.map {
                Self.conflictTriggers(for: candidate, in: $0.id, tree: tree)
            } ?? Self.conflictTriggersWithoutGroup(for: candidate)
            return rawList.map { entry in
                let fires = candidate.resolvedDelimiterMode(
                    forTrigger: entry.trigger,
                    policy: candidateRules?.effectiveExpansionPolicy
                ) == .immediate
                return CandidateRef(
                    id: candidate.id,
                    groupName: candidateGroupName,
                    trigger: entry.trigger,
                    slot: entry.slot,
                    lower: entry.trigger.lowercased(),
                    caseSensitive: candidateCaseSensitive,
                    firesWithoutTerminator: fires,
                    scope: candidateScope
                )
            }
        }()

        // Collect all active triggers from other enabled snippets in overlapping scopes.
        var otherEntries: [CandidateRef] = []
        for group in groups {
            guard let rules = tree.resolvedRules(for: group.id), rules.effectiveEnabled else { continue }
            for snippet in group.snippets {
                guard snippet.enabled, snippet.isTypedTriggerExpandable else { continue }
                if let excludingID, snippet.id == excludingID { continue }
                guard snippet.id != candidate.id else { continue }
                guard snippet.isRegexTrigger == candidate.isRegexTrigger else { continue }
                guard let existingScope = Self.effectiveScope(of: snippet, rules: rules),
                      candidateScope.overlaps(existingScope) else { continue }

                let existingCaseSensitive = snippet.resolvedCaseMode(
                    groupCaseMode: rules.effectiveCaseMode
                ).isCaseSensitive
                let triggers = Self.conflictTriggers(for: snippet, in: group.id, tree: tree)
                for (trigger, slot) in triggers where !trigger.isEmpty {
                    let fires = snippet.resolvedDelimiterMode(
                        forTrigger: trigger,
                        policy: rules.effectiveExpansionPolicy
                    ) == .immediate
                    otherEntries.append(CandidateRef(
                        id: snippet.id,
                        groupName: group.name,
                        trigger: trigger,
                        slot: slot,
                        lower: trigger.lowercased(),
                        caseSensitive: existingCaseSensitive,
                        firesWithoutTerminator: fires,
                        scope: existingScope
                    ))
                }
            }
        }

        // 1. Duplicate triggers (intra-snippet siblings or cross-snippet).
        var bestDuplicate: TriggerConflict?
        for (cIdx, cand) in candidateTriggers.enumerated() {
            var dupIDs: [UUID] = []
            var dupGroups: [String] = []
            var dupSlots: [TriggerSlot] = []
            for (sIdx, sibling) in candidateTriggers.enumerated() where sIdx != cIdx {
                let matches = cand.caseSensitive
                    ? (sibling.trigger == cand.trigger)
                    : (sibling.lower == cand.lower)
                if matches {
                    dupIDs.append(sibling.id)
                    dupGroups.append(sibling.groupName)
                    dupSlots.append(sibling.slot)
                }
            }
            for other in otherEntries where other.lower == cand.lower && other.caseSensitive == cand.caseSensitive {
                if !cand.caseSensitive || other.trigger == cand.trigger {
                    dupIDs.append(other.id)
                    dupGroups.append(other.groupName)
                    dupSlots.append(other.slot)
                }
            }
            if !dupIDs.isEmpty {
                dupIDs.append(candidate.id)
                dupGroups.append(candidateGroupName)
                dupSlots.append(cand.slot)
                let conflict = TriggerConflict(
                    kind: .duplicateTrigger,
                    trigger: cand.caseSensitive ? cand.trigger : cand.lower,
                    snippetIDs: dupIDs,
                    groupNames: dupGroups,
                    triggerSlots: dupSlots
                )
                if let current = bestDuplicate {
                    if conflict.trigger < current.trigger {
                        bestDuplicate = conflict
                    }
                } else {
                    bestDuplicate = conflict
                }
            }
        }
        if let bestDuplicate { return bestDuplicate }

        // 2. Case shadows (cross-snippet with opposite case-sensitivity on same folded key).
        var bestCaseShadow: TriggerConflict?
        for cand in candidateTriggers {
            var sameFoldedIDs: [UUID] = []
            var sameFoldedGroups: [String] = []
            var sameFoldedSlots: [TriggerSlot] = []
            var hasOppositeCase = false
            for other in otherEntries where other.lower == cand.lower {
                sameFoldedIDs.append(other.id)
                sameFoldedGroups.append(other.groupName)
                sameFoldedSlots.append(other.slot)
                if other.caseSensitive != cand.caseSensitive {
                    hasOppositeCase = true
                }
            }
            if hasOppositeCase {
                sameFoldedIDs.append(candidate.id)
                sameFoldedGroups.append(candidateGroupName)
                sameFoldedSlots.append(cand.slot)
                let conflict = TriggerConflict(
                    kind: .caseShadow,
                    trigger: cand.lower,
                    snippetIDs: sameFoldedIDs,
                    groupNames: sameFoldedGroups,
                    triggerSlots: sameFoldedSlots
                )
                if let current = bestCaseShadow {
                    if conflict.trigger < current.trigger {
                        bestCaseShadow = conflict
                    }
                } else {
                    bestCaseShadow = conflict
                }
            }
        }
        if let bestCaseShadow { return bestCaseShadow }

        // Regex triggers do not participate in literal prefix-shadowing.
        guard !candidate.isRegexTrigger else { return nil }

        // 3. Prefix shadows (candidate shadowing sibling/other, or other shadowing candidate).
        var bestPrefixConflict: TriggerConflict?

        func considerPrefixConflict(_ conflict: TriggerConflict) {
            if let current = bestPrefixConflict {
                if conflict.trigger != current.trigger {
                    if conflict.trigger < current.trigger {
                        bestPrefixConflict = conflict
                    }
                } else if (conflict.snippetIDs.first?.uuidString ?? "") < (current.snippetIDs.first?.uuidString ?? "") {
                    bestPrefixConflict = conflict
                }
            } else {
                bestPrefixConflict = conflict
            }
        }

        // 3a. Candidate trigger shadowing sibling triggers or other snippets' triggers.
        for (cIdx, cand) in candidateTriggers.enumerated() where cand.firesWithoutTerminator {
            var shadowed: [CandidateRef] = []
            for (sIdx, sibling) in candidateTriggers.enumerated() where sIdx != cIdx {
                if Self.prefixShadows(
                    shadowerTrigger: cand.trigger,
                    shadowerLower: cand.lower,
                    shadowerCaseSensitive: cand.caseSensitive,
                    victimTrigger: sibling.trigger,
                    victimLower: sibling.lower,
                    victimCaseSensitive: sibling.caseSensitive
                ) {
                    shadowed.append(sibling)
                }
            }
            for other in otherEntries
            where Self.prefixShadows(
                shadowerTrigger: cand.trigger,
                shadowerLower: cand.lower,
                shadowerCaseSensitive: cand.caseSensitive,
                victimTrigger: other.trigger,
                victimLower: other.lower,
                victimCaseSensitive: other.caseSensitive
            ) {
                shadowed.append(other)
            }
            if !shadowed.isEmpty {
                let ordered = shadowed.sorted { $0.trigger < $1.trigger }
                considerPrefixConflict(TriggerConflict(
                    kind: .prefixShadow,
                    trigger: cand.trigger,
                    snippetIDs: [candidate.id] + ordered.map(\.id),
                    groupNames: [candidateGroupName] + ordered.map(\.groupName),
                    blockedTriggers: ordered.map(\.trigger),
                    triggerSlots: [cand.slot] + ordered.map(\.slot)
                ))
            }
        }

        // 3b. Existing snippet trigger shadowing any candidate trigger.
        var bestExistingShadower: CandidateRef?
        for other in otherEntries where other.firesWithoutTerminator {
            let shadowsAnyCandidate = candidateTriggers.contains { cand in
                Self.prefixShadows(
                    shadowerTrigger: other.trigger,
                    shadowerLower: other.lower,
                    shadowerCaseSensitive: other.caseSensitive,
                    victimTrigger: cand.trigger,
                    victimLower: cand.lower,
                    victimCaseSensitive: cand.caseSensitive
                )
            }
            guard shadowsAnyCandidate else { continue }
            if let current = bestExistingShadower {
                if other.trigger != current.trigger {
                    if other.trigger < current.trigger { bestExistingShadower = other }
                } else if other.id.uuidString < current.id.uuidString {
                    bestExistingShadower = other
                }
            } else {
                bestExistingShadower = other
            }
        }

        if let shadower = bestExistingShadower {
            var blocked: [(id: UUID, groupName: String, trigger: String, slot: TriggerSlot)] = []
            for group in groups {
                guard let rules = tree.resolvedRules(for: group.id), rules.effectiveEnabled else { continue }
                for snippet in group.snippets {
                    guard snippet.enabled, snippet.isTypedTriggerExpandable else { continue }
                    if let excludingID, snippet.id == excludingID { continue }
                    guard snippet.id != candidate.id, snippet.id != shadower.id else { continue }
                    guard let existingScope = Self.effectiveScope(of: snippet, rules: rules),
                          shadower.scope.overlaps(existingScope) else { continue }
                    let victimCaseSensitive = snippet.resolvedCaseMode(
                        groupCaseMode: rules.effectiveCaseMode
                    ).isCaseSensitive
                    for (trigger, slot) in Self.conflictTriggers(for: snippet, in: group.id, tree: tree)
                    where !trigger.isEmpty {
                        if Self.prefixShadows(
                            shadowerTrigger: shadower.trigger,
                            shadowerLower: shadower.lower,
                            shadowerCaseSensitive: shadower.caseSensitive,
                            victimTrigger: trigger,
                            victimLower: trigger.lowercased(),
                            victimCaseSensitive: victimCaseSensitive
                        ) {
                            blocked.append((id: snippet.id, groupName: group.name, trigger: trigger, slot: slot))
                        }
                    }
                }
            }
            for cand in candidateTriggers
            where Self.prefixShadows(
                shadowerTrigger: shadower.trigger,
                shadowerLower: shadower.lower,
                shadowerCaseSensitive: shadower.caseSensitive,
                victimTrigger: cand.trigger,
                victimLower: cand.lower,
                victimCaseSensitive: cand.caseSensitive
            ) {
                blocked.append((id: candidate.id, groupName: candidateGroupName, trigger: cand.trigger, slot: cand.slot))
            }
            if !blocked.isEmpty {
                let ordered = blocked.sorted { $0.trigger < $1.trigger }
                considerPrefixConflict(TriggerConflict(
                    kind: .prefixShadow,
                    trigger: shadower.trigger,
                    snippetIDs: [shadower.id] + ordered.map(\.id),
                    groupNames: [shadower.groupName] + ordered.map(\.groupName),
                    blockedTriggers: ordered.map(\.trigger),
                    triggerSlots: [shadower.slot] + ordered.map(\.slot)
                ))
            }
        }

        return bestPrefixConflict
    }

    /// Returns all effective triggers of `snippet` inside `groupID` for conflict detection along
    /// with their originating `TriggerSlot`, preserving duplicate aliases so intra-snippet
    /// duplicates are surfaced.
    private static func conflictTriggers(
        for snippet: SnippetModel,
        in groupID: UUID,
        tree: SnippetGroupTree
    ) -> [(trigger: String, slot: TriggerSlot)] {
        let primary = tree.effectiveTrigger(for: snippet, in: groupID)
        guard !primary.isEmpty else { return [] }
        guard snippet.isTypedTriggerExpandable, snippet.isLiteralTrigger, !snippet.triggerAliases.isEmpty else {
            return [(trigger: primary, slot: .primary)]
        }
        let affixes = snippet.ignoreGroupAffixes ? (prefix: "", suffix: "") : tree.resolvedAffixes(for: groupID)
        let hasAffixes = !affixes.prefix.isEmpty || !affixes.suffix.isEmpty
        var result: [(trigger: String, slot: TriggerSlot)] = [(trigger: primary, slot: .primary)]
        for rawAlias in snippet.triggerAliases {
            let trimmed = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let effective = hasAffixes ? (affixes.prefix + trimmed + affixes.suffix) : trimmed
            result.append((trigger: effective, slot: .alias(raw: rawAlias)))
        }
        return result
    }

    /// Fallback trigger list for conflict detection when no group context is available.
    private static func conflictTriggersWithoutGroup(for snippet: SnippetModel) -> [(trigger: String, slot: TriggerSlot)] {
        guard !snippet.triggerKeyword.isEmpty else { return [] }
        guard snippet.isTypedTriggerExpandable, snippet.isLiteralTrigger, !snippet.triggerAliases.isEmpty else {
            return [(trigger: snippet.triggerKeyword, slot: .primary)]
        }
        var result: [(trigger: String, slot: TriggerSlot)] = [(trigger: snippet.triggerKeyword, slot: .primary)]
        for rawAlias in snippet.triggerAliases {
            let trimmed = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result.append((trigger: trimmed, slot: .alias(raw: rawAlias)))
            }
        }
        return result
    }

    /// Computes the folded effective app scope of `snippet` using resolved ancestor `rules`,
    /// returning `nil` if contradictory group + snippet app limits make the snippet unreachable
    /// everywhere. Callers skip disabled groups themselves: a candidate with no chosen group is
    /// still checked when every group is disabled.
    private static func effectiveScope(of snippet: SnippetModel, rules: ResolvedGroupRules?) -> EffectiveAppScope? {
        var copy = snippet
        if let rules {
            for scopeGroup in rules.activeScopeGroups {
                foldGroupScope(of: scopeGroup, into: &copy)
            }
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
