import Foundation

/// Mode-aware effective rules resolved for one `SnippetGroup` across its ancestor chain in
/// `SnippetGroupTree`.
public struct ResolvedGroupRules: Equatable {
    public let group: SnippetGroup
    /// Logical AND of `enabled` across the group and all of its ancestors.
    public let effectiveEnabled: Bool
    /// Logical AND of `includeInQuickSearch` across the group and all of its ancestors.
    public let effectiveIncludeInQuickSearch: Bool
    /// Root-to-leaf slice of groups whose scope rules apply to this group, starting at the
    /// deepest group marked `.overrideParentScope` (or the root if none override).
    public let activeScopeGroups: [SnippetGroup]
    /// Nearest ancestor (or self) `ExpansionPolicy`, or `nil` if none in the chain define one.
    public let effectiveExpansionPolicy: ExpansionPolicy?
    /// Nearest ancestor (or self) `CaseMatchingMode`, or `nil` if none in the chain define one.
    public let effectiveCaseMode: CaseMatchingMode?
    /// True when this group is a non-root subgroup explicitly set to `.overrideParentScope`.
    public let isOverridingParentScope: Bool

    public var hasAnyScope: Bool {
        activeScopeGroups.contains(where: \.hasAnyScope)
    }

    public func appliesTo(bundleID: String?) -> Bool {
        activeScopeGroups.allSatisfy { $0.appliesTo(bundleID: bundleID) }
    }

    public func appliesTo(context: ScopeMatchContext) -> Bool {
        activeScopeGroups.allSatisfy { $0.appliesTo(context: context) }
    }
}

/// Pure parent-child hierarchy projection over the flat `SnippetDocument.groups` array.
///
/// The on-disk schema stays flat at `schemaVersion = 3` (`SnippetGroup.parentID: UUID?`).
/// This helper resolves that flat list into a cycle-free, bounded-depth tree while treating
/// orphaned or cyclic `parentID` references as root groups so no group is ever lost.
public struct SnippetGroupTree: Equatable {
    /// Maximum supported nesting depth (1 = root, 2 = child, 3 = grandchild).
    public static let maxNestingDepth = 3

    public let groups: [SnippetGroup]
    private let groupByID: [UUID: SnippetGroup]
    private let groupIDBySnippetID: [UUID: UUID]
    private let resolvedParentByID: [UUID: UUID]
    private let rootIDs: [UUID]
    private let childIDsByParent: [UUID: [UUID]]

    public init(groups: [SnippetGroup]) {
        self.groups = groups

        var byID: [UUID: SnippetGroup] = [:]
        var snippetOwner: [UUID: UUID] = [:]
        var uniqueOrder: [UUID] = []
        byID.reserveCapacity(groups.count)
        uniqueOrder.reserveCapacity(groups.count)
        for group in groups where byID[group.id] == nil {
            byID[group.id] = group
            uniqueOrder.append(group.id)
            for snippet in group.snippets where snippetOwner[snippet.id] == nil {
                snippetOwner[snippet.id] = group.id
            }
        }
        self.groupByID = byID
        self.groupIDBySnippetID = snippetOwner

        // Resolve valid parent links, rejecting missing parents, self-links, and ancestor cycles.
        // We break cycles deterministically by checking whether linking `id -> parentID` would
        // close a loop through already-accepted parent edges.
        var acceptedParent: [UUID: UUID] = [:]
        acceptedParent.reserveCapacity(uniqueOrder.count)

        for id in uniqueOrder {
            guard let rawParent = byID[id]?.parentID,
                  rawParent != id,
                  byID[rawParent] != nil else {
                continue
            }

            // Walk ancestors along already-accepted edges starting from `rawParent`.
            // If we ever reach `id` (or loop), accepting `id -> rawParent` would create a cycle.
            var cursor: UUID? = rawParent
            var visited: Set<UUID> = [id]
            var createsCycle = false
            while let current = cursor {
                if visited.contains(current) {
                    createsCycle = true
                    break
                }
                visited.insert(current)
                cursor = acceptedParent[current]
            }
            if !createsCycle {
                acceptedParent[id] = rawParent
            }
        }

        self.resolvedParentByID = acceptedParent

        var roots: [UUID] = []
        var childrenMap: [UUID: [UUID]] = [:]
        for id in uniqueOrder {
            if let parentID = acceptedParent[id] {
                childrenMap[parentID, default: []].append(id)
            } else {
                roots.append(id)
            }
        }
        self.rootIDs = roots
        self.childIDsByParent = childrenMap
    }

    public func group(for id: UUID) -> SnippetGroup? {
        groupByID[id]
    }

    public func groupID(forSnippetID snippetID: UUID) -> UUID? {
        groupIDBySnippetID[snippetID]
    }

    public func effectiveParentID(for groupID: UUID) -> UUID? {
        resolvedParentByID[groupID]
    }

    public func rootGroups() -> [SnippetGroup] {
        rootIDs.compactMap { groupByID[$0] }
    }

    public func children(of parentID: UUID?) -> [SnippetGroup] {
        guard let parentID else { return rootGroups() }
        return (childIDsByParent[parentID] ?? []).compactMap { groupByID[$0] }
    }

    public func hasChildren(_ groupID: UUID) -> Bool {
        !(childIDsByParent[groupID]?.isEmpty ?? true)
    }

    /// 1-indexed depth (1 for root, 2 for child, 3 for grandchild). Returns 0 if `groupID` is unknown.
    public func depth(of groupID: UUID) -> Int {
        guard groupByID[groupID] != nil else { return 0 }
        var level = 1
        var cursor = resolvedParentByID[groupID]
        var guardCount = 0
        while let parent = cursor, guardCount <= groupByID.count {
            level += 1
            cursor = resolvedParentByID[parent]
            guardCount += 1
        }
        return level
    }

    /// Height of the subtree rooted at `groupID` (1 for a leaf group). Returns 0 if unknown.
    public func subtreeHeight(of groupID: UUID) -> Int {
        guard groupByID[groupID] != nil else { return 0 }
        guard let children = childIDsByParent[groupID], !children.isEmpty else { return 1 }
        var maxChildHeight = 0
        for childID in children {
            maxChildHeight = max(maxChildHeight, subtreeHeight(of: childID))
        }
        return 1 + maxChildHeight
    }

    /// All ancestor IDs from immediate parent up to the root.
    public func ancestorIDs(of groupID: UUID) -> [UUID] {
        var result: [UUID] = []
        var cursor = resolvedParentByID[groupID]
        var guardCount = 0
        while let parent = cursor, guardCount <= groupByID.count {
            result.append(parent)
            cursor = resolvedParentByID[parent]
            guardCount += 1
        }
        return result
    }

    /// Resolves composed trigger affixes along the cycle-free ancestor chain from root to `groupID`.
    /// Prefixes concatenate outer-to-inner (root -> leaf); suffixes concatenate inner-to-outer (leaf -> root).
    public func resolvedAffixes(for groupID: UUID) -> (prefix: String, suffix: String) {
        guard groupByID[groupID] != nil else { return ("", "") }
        let rootToLeaf = ancestorIDs(of: groupID).reversed() + [groupID]
        var prefix = ""
        for id in rootToLeaf {
            if let group = groupByID[id], !group.triggerPrefix.isEmpty {
                prefix += group.triggerPrefix
            }
        }
        var suffix = ""
        for id in rootToLeaf.reversed() {
            if let group = groupByID[id], !group.triggerSuffix.isEmpty {
                suffix += group.triggerSuffix
            }
        }
        return (prefix: prefix, suffix: suffix)
    }

    /// Resolves effective enabled state, Quick Search visibility, mode-aware active scope chain,
    /// expansion policy, and case mode by walking root-to-leaf (bounded by `maxNestingDepth`).
    ///
    /// - `effectiveEnabled` and `effectiveIncludeInQuickSearch` always AND across every ancestor
    ///   (a disabled or Quick-Search-hidden ancestor suppresses all descendants even when a
    ///   descendant sets `.overrideParentScope`).
    /// - `activeScopeGroups` stops inheriting ancestor scopes above the nearest group marked
    ///   `.overrideParentScope`.
    /// - `effectiveExpansionPolicy` and `effectiveCaseMode` resolve from the nearest ancestor
    ///   (including `groupID` itself) that defines them.
    public func resolvedRules(for groupID: UUID) -> ResolvedGroupRules? {
        guard let group = groupByID[groupID] else { return nil }
        let fullChain = (ancestorIDs(of: groupID).reversed() + [groupID]).compactMap { groupByID[$0] }
        let boundedChain = fullChain.count > Self.maxNestingDepth
            ? Array(fullChain.suffix(Self.maxNestingDepth))
            : fullChain

        let effectiveEnabled = fullChain.allSatisfy(\.enabled)
        let effectiveIncludeInQuickSearch = fullChain.allSatisfy(\.includeInQuickSearch)
        let scopeStartIndex = boundedChain.lastIndex(where: { $0.scopeInheritanceMode == .overrideParentScope }) ?? 0
        let activeScopeGroups = Array(boundedChain[scopeStartIndex...])
        let effectiveExpansionPolicy = boundedChain.reversed().compactMap(\.expansionPolicy).first
        let effectiveCaseMode = boundedChain.reversed().compactMap(\.caseMode).first
        let isOverridingParentScope = fullChain.count > 1 && group.scopeInheritanceMode == .overrideParentScope

        return ResolvedGroupRules(
            group: group,
            effectiveEnabled: effectiveEnabled,
            effectiveIncludeInQuickSearch: effectiveIncludeInQuickSearch,
            activeScopeGroups: activeScopeGroups,
            effectiveExpansionPolicy: effectiveExpansionPolicy,
            effectiveCaseMode: effectiveCaseMode,
            isOverridingParentScope: isOverridingParentScope
        )
    }

    /// `group.enabled` ANDed with every ancestor, so exports and the CLI agree with the matcher.
    public func isEffectivelyEnabled(_ group: SnippetGroup) -> Bool {
        resolvedRules(for: group.id)?.effectiveEnabled ?? group.enabled
    }

    /// Resolves affixes inherited strictly from `groupID`'s ancestors (excluding `groupID` itself).
    public func inheritedAffixes(for groupID: UUID) -> (prefix: String, suffix: String) {
        guard let parentID = resolvedParentByID[groupID] else { return ("", "") }
        return resolvedAffixes(for: parentID)
    }

    /// Returns the effective trigger for `snippet` inside `groupID` after applying composed group affixes.
    /// Never applies affixes to secrets, empty triggers, regex triggers, or snippets with `ignoreGroupAffixes == true`.
    public func effectiveTrigger(for snippet: SnippetModel, in groupID: UUID) -> String {
        guard !snippet.triggerKeyword.isEmpty,
              snippet.isTypedTriggerExpandable,
              !snippet.isRegexTrigger,
              !snippet.ignoreGroupAffixes else {
            return snippet.triggerKeyword
        }
        let affixes = resolvedAffixes(for: groupID)
        guard !affixes.prefix.isEmpty || !affixes.suffix.isEmpty else {
            return snippet.triggerKeyword
        }
        return affixes.prefix + snippet.triggerKeyword + affixes.suffix
    }

    /// Returns all effective triggers (primary + unique non-empty aliases) for `snippet` inside
    /// `groupID` after applying composed group affixes.
    public func effectiveTriggers(for snippet: SnippetModel, in groupID: UUID) -> [String] {
        let rawTriggers = snippet.allTriggers
        guard !rawTriggers.isEmpty else { return [] }
        guard snippet.isTypedTriggerExpandable,
              !snippet.isRegexTrigger,
              !snippet.ignoreGroupAffixes else {
            return rawTriggers
        }
        let affixes = resolvedAffixes(for: groupID)
        guard !affixes.prefix.isEmpty || !affixes.suffix.isEmpty else {
            return rawTriggers
        }
        return rawTriggers.map { affixes.prefix + $0 + affixes.suffix }
    }

    /// Returns all snippets in `groupID`'s subtree whose composed effective trigger (primary or alias)
    /// exceeds `limit`.
    public func triggersExceedingMatchableLimit(
        inSubtreeOf groupID: UUID,
        limit: Int = AbbreviationMatcher.matchableTriggerLimit
    ) -> [(snippet: SnippetModel, effectiveTrigger: String)] {
        var violations: [(snippet: SnippetModel, effectiveTrigger: String)] = []
        for id in subtreeIDs(of: groupID) {
            guard let group = groupByID[id] else { continue }
            for snippet in group.snippets {
                guard !snippet.triggerKeyword.isEmpty,
                      snippet.isTypedTriggerExpandable,
                      !snippet.isRegexTrigger,
                      !snippet.ignoreGroupAffixes else { continue }
                for resolved in effectiveTriggers(for: snippet, in: id) where resolved.count > limit {
                    violations.append((snippet: snippet, effectiveTrigger: resolved))
                }
            }
        }
        return violations
    }

    /// Strict descendant group IDs (excluding `groupID` itself).
    public func descendantIDs(of groupID: UUID) -> Set<UUID> {
        var result: Set<UUID> = []
        var stack = childIDsByParent[groupID] ?? []
        while let current = stack.popLast() {
            if result.insert(current).inserted, let next = childIDsByParent[current] {
                stack.append(contentsOf: next)
            }
        }
        return result
    }

    /// Pre-order traversal of `groupID` followed by all descendants.
    public func subtreeIDs(of groupID: UUID) -> [UUID] {
        guard groupByID[groupID] != nil else { return [] }
        var result: [UUID] = []
        func visit(_ id: UUID) {
            result.append(id)
            for childID in childIDsByParent[id] ?? [] {
                visit(childID)
            }
        }
        visit(groupID)
        return result
    }

    /// All snippets in `groupID` and all of its descendant groups, in pre-order.
    public func snippets(inSubtreeOf groupID: UUID) -> [SnippetModel] {
        var pool: [SnippetModel] = []
        for id in subtreeIDs(of: groupID) {
            if let group = groupByID[id] {
                pool.append(contentsOf: group.snippets)
            }
        }
        return pool
    }

    /// Total snippet count across `groupID` and all of its descendant groups.
    public func totalSnippetCount(inSubtreeOf groupID: UUID) -> Int {
        subtreeIDs(of: groupID).reduce(0) { partial, id in
            partial + (groupByID[id]?.snippets.count ?? 0)
        }
    }

    /// True if a new leaf subgroup can be created under `parentID` without exceeding `maxDepth`.
    public func canAddChild(to parentID: UUID?, maxDepth: Int = SnippetGroupTree.maxNestingDepth) -> Bool {
        guard let parentID else { return maxDepth >= 1 }
        let parentDepth = depth(of: parentID)
        return parentDepth > 0 && parentDepth < maxDepth
    }

    /// True if `groupID` can be reparented under `newParentID` without creating a cycle or exceeding `maxDepth`.
    public func canReparent(
        groupID: UUID,
        toParent newParentID: UUID?,
        maxDepth: Int = SnippetGroupTree.maxNestingDepth
    ) -> Bool {
        guard groupByID[groupID] != nil else { return false }
        guard let targetParentID = newParentID else {
            return subtreeHeight(of: groupID) <= maxDepth
        }
        guard targetParentID != groupID else { return false }
        guard groupByID[targetParentID] != nil else { return false }
        guard !descendantIDs(of: groupID).contains(targetParentID) else { return false }
        return depth(of: targetParentID) + subtreeHeight(of: groupID) <= maxDepth
    }

    /// Flattened pre-order list of groups with their 1-indexed depth (useful for menus and pickers).
    public func flattenedGroupsWithDepth() -> [(group: SnippetGroup, depth: Int)] {
        var result: [(group: SnippetGroup, depth: Int)] = []
        result.reserveCapacity(groupByID.count)
        func visit(_ id: UUID, depth: Int) {
            guard let group = groupByID[id] else { return }
            result.append((group: group, depth: depth))
            for childID in childIDsByParent[id] ?? [] {
                visit(childID, depth: depth + 1)
            }
        }
        for rootID in rootIDs {
            visit(rootID, depth: 1)
        }
        return result
    }

    /// Validates and applies a reparenting mutation in-place on a flat `[SnippetGroup]` array.
    @discardableResult
    public static func reparenting(
        _ groupID: UUID,
        toParent newParentID: UUID?,
        in groups: inout [SnippetGroup],
        maxDepth: Int = SnippetGroupTree.maxNestingDepth
    ) -> Bool {
        let tree = SnippetGroupTree(groups: groups)
        guard tree.canReparent(groupID: groupID, toParent: newParentID, maxDepth: maxDepth),
              let index = groups.firstIndex(where: { $0.id == groupID }) else {
            return false
        }
        groups[index].parentID = newParentID
        return true
    }
}
