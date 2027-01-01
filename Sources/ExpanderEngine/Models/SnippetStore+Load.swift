import CryptoKit
import Foundation

extension SnippetStore {
    public func consumeLastLoadIssue() -> LoadIssue? {
        lock.lock()
        defer { lock.unlock() }
        let issue = _lastLoadIssue
        _lastLoadIssue = nil
        return issue
    }

    @discardableResult
    public func addListener(_ listener: @escaping ([SnippetModel]) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        listeners[token] = listener
        let primary = _cachedGroups ?? loadGroupsUnlocked()
        let coordinator = _mountCoordinator
        let subscriptionManager = _remoteSubscriptionManager
        lock.unlock()
        let merged = primary + Self.secondaryGroups(
            mountCoordinator: coordinator,
            subscriptionManager: subscriptionManager
        )
        listener(Self.expandableSnippets(in: merged))
        return token
    }

    @discardableResult
    public func addGroupListener(_ listener: @escaping ([SnippetGroup]) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        groupListeners[token] = listener
        let primary = _cachedGroups ?? loadGroupsUnlocked()
        let coordinator = _mountCoordinator
        let subscriptionManager = _remoteSubscriptionManager
        lock.unlock()
        let merged = primary + Self.secondaryGroups(
            mountCoordinator: coordinator,
            subscriptionManager: subscriptionManager
        )
        listener(merged)
        return token
    }

    /// §1.4: fires with the current failure (or `nil` when clear) on registration and
    /// on every subsequent change, so the UI can show "your edit did not save".
    @discardableResult
    public func addSaveFailureListener(_ listener: @escaping (SaveOutcome?) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        saveFailureListeners[token] = listener
        lock.unlock()
        listener(lastSaveFailure)
        return token
    }

    /// Fires with the current advisory rolling-backup warning (or `nil` when clear) on
    /// registration and on every subsequent change.
    @discardableResult
    public func addBackupWarningListener(_ listener: @escaping (String?) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        backupWarningListeners[token] = listener
        lock.unlock()
        listener(lastBackupWarning)
        return token
    }

    /// §1.13: fires with the current unresolved iCloud conflict versions.
    @discardableResult
    public func addConflictListener(_ listener: @escaping ([ConflictVersion]) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        conflictListeners[token] = listener
        lock.unlock()
        listener(pendingConflicts())
        return token
    }

    public func removeListener(token: UUID) {
        lock.lock()
        listeners.removeValue(forKey: token)
        groupListeners.removeValue(forKey: token)
        saveFailureListeners.removeValue(forKey: token)
        backupWarningListeners.removeValue(forKey: token)
        conflictListeners.removeValue(forKey: token)
        lock.unlock()
    }

    public func loadSnippets() -> [SnippetModel] {
        loadGroups().flatMap(\.snippets)
    }

    /// The library as the *matcher* must see it: a snippet in a disabled group is disabled.
    ///
    /// `group.enabled` was honoured by `SnippetExporter` and by `SnippetSearch.makeIndex`, but
    /// by nothing on the expansion path — the engine is handed `groups.flatMap(\.snippets)` and
    /// `AbbreviationMatcher` only checks `snippet.enabled`. Switching a group off therefore
    /// changed what you could search and what you exported, and left every trigger in it firing.
    ///
    /// Snippets are returned *disabled* rather than dropped so that callers counting the library
    /// still see them, and so the one filter every consumer already applies (`snippet.enabled`)
    /// is the only rule anyone has to know. The group flag may only ever subtract: a snippet the
    /// user switched off by hand stays off in an enabled group.
    public static func expandableSnippets(in groups: [SnippetGroup]) -> [SnippetModel] {
        let tree = SnippetGroupTree(groups: groups)
        return groups.flatMap { group -> [SnippetModel] in
            let rules = tree.resolvedRules(for: group.id)
            let affixes = tree.resolvedAffixes(for: group.id)
            let hasAffixes = !affixes.prefix.isEmpty || !affixes.suffix.isEmpty
            return group.snippets.map { snippet in
                var copy = snippet
                if copy.mountOrigin == nil {
                    copy.mountOrigin = group.mountOrigin
                }
                if let rules {
                    foldResolvedGroupRules(rules, into: &copy)
                } else {
                    if !group.enabled { copy.enabled = false }
                    foldGroupScope(of: group, into: &copy)
                    foldGroupPolicy(of: group, into: &copy)
                    foldGroupCaseMode(of: group, into: &copy)
                }
                if hasAffixes,
                   !copy.triggerKeyword.isEmpty,
                   copy.isTypedTriggerExpandable,
                   !copy.isRegexTrigger,
                   !copy.ignoreGroupAffixes {
                    let composed = affixes.prefix + copy.triggerKeyword + affixes.suffix
                    let storedAliases = copy.triggerAliases
                    let composedAliases: [String] = copy.isLiteralTrigger
                        ? storedAliases.map { alias in
                            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                            return trimmed.isEmpty ? alias : (affixes.prefix + trimmed + affixes.suffix)
                        }
                        : storedAliases
                    copy.foldedGroupAffixes = SnippetModel.FoldedGroupAffixes(
                        storedTrigger: copy.triggerKeyword,
                        composedTrigger: composed,
                        storedAliases: storedAliases,
                        composedAliases: composedAliases
                    )
                    copy.triggerKeyword = composed
                    copy.triggerAliases = composedAliases
                }
                return copy
            }
        }
    }

    /// Folds the mode-aware resolved ancestor rules into a runtime copy of `snippet`.
    static func foldResolvedGroupRules(_ rules: ResolvedGroupRules, into snippet: inout SnippetModel) {
        if !rules.effectiveEnabled {
            snippet.enabled = false
        }
        for scopeGroup in rules.activeScopeGroups {
            foldGroupScope(of: scopeGroup, into: &snippet)
        }
        if let policy = rules.effectiveExpansionPolicy {
            foldGroupPolicy(policy, into: &snippet)
        }
        if let caseMode = rules.effectiveCaseMode {
            foldGroupCaseMode(caseMode, into: &snippet)
        }
    }

    /// Folds the parent group's `ExpansionPolicy` into the runtime copy of each snippet.
    ///
    /// A snippet's own `delimiterModeOverride` still takes precedence over `policy.delimiterMode`,
    /// while `policy.delimiterSet` always applies when the resolved mode requires a delimiter.
    private static func foldGroupPolicy(of group: SnippetGroup, into snippet: inout SnippetModel) {
        guard let policy = group.expansionPolicy else { return }
        foldGroupPolicy(policy, into: &snippet)
    }

    private static func foldGroupPolicy(_ policy: ExpansionPolicy, into snippet: inout SnippetModel) {
        snippet.foldedExpansionPolicy = policy
        if snippet.delimiterModeOverride == nil {
            snippet.requireWordBoundary = policy.delimiterMode.requiresDelimiter
        }
    }

    /// Folds the parent group's `caseMode` into the runtime copy of each snippet.
    ///
    /// A snippet's own `caseModeOverride` takes precedence over `group.caseMode`. When
    /// `group.caseMode` is `nil`, the snippet keeps its legacy `isCaseSensitive` and
    /// `propagateCase` flags untouched.
    private static func foldGroupCaseMode(of group: SnippetGroup, into snippet: inout SnippetModel) {
        guard let groupCaseMode = group.caseMode else { return }
        foldGroupCaseMode(groupCaseMode, into: &snippet)
    }

    private static func foldGroupCaseMode(_ groupCaseMode: CaseMatchingMode, into snippet: inout SnippetModel) {
        snippet.foldedGroupCaseMode = groupCaseMode
        if snippet.caseModeOverride == nil {
            snippet.isCaseSensitive = groupCaseMode.isCaseSensitive
            snippet.propagateCase = groupCaseMode.propagateCase
        }
    }

    /// Merges a group's app scope into one of its snippets.
    ///
    /// Blocking unions — a snippet is suppressed if *either* list suppresses it, and subtraction
    /// needs no tie-break. Limiting intersects, because both lists have to allow the app.
    ///
    /// The case that needs care is two `includeApps` lists that do not overlap. The intersection
    /// is empty, and an empty `includeApps` means "everywhere" — so writing it back would turn
    /// two contradictory limits into no limit at all, which is the exact inversion of what the
    /// user asked for. Such a snippet can never fire anywhere, so it is disabled instead.
    static func foldGroupScope(of group: SnippetGroup, into snippet: inout SnippetModel) {
        guard group.hasAnyScope else { return }

        for blocked in group.excludeApps
        where !snippet.excludeApps.contains(where: { $0.caseInsensitiveCompare(blocked) == .orderedSame }) {
            snippet.excludeApps.append(blocked)
        }

        if !group.includeApps.isEmpty {
            if snippet.includeApps.isEmpty {
                snippet.includeApps = group.includeApps
            } else {
                var narrowed: [String] = []
                for candidate in snippet.includeApps {
                    for groupRule in group.includeApps {
                        if ScopePatternMatcher.matchesBundleID(candidate, rule: groupRule) {
                            if !narrowed.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                                narrowed.append(candidate)
                            }
                        } else if ScopePatternMatcher.matchesBundleID(groupRule, rule: candidate) {
                            if !narrowed.contains(where: { $0.caseInsensitiveCompare(groupRule) == .orderedSame }) {
                                narrowed.append(groupRule)
                            }
                        }
                    }
                }
                if narrowed.isEmpty {
                    snippet.enabled = false
                } else {
                    snippet.includeApps = narrowed
                }
            }
        }

        for blockedTitle in group.excludeWindowTitles
        where !snippet.excludeWindowTitles.contains(where: { $0.caseInsensitiveCompare(blockedTitle) == .orderedSame }) {
            snippet.excludeWindowTitles.append(blockedTitle)
        }

        for blockedRegex in group.excludeWindowTitleRegexes
        where !snippet.excludeWindowTitleRegexes.contains(blockedRegex) {
            snippet.excludeWindowTitleRegexes.append(blockedRegex)
        }

        let groupHasTitleIncludes = !group.includeWindowTitles.isEmpty || !group.includeWindowTitleRegexes.isEmpty
        if groupHasTitleIncludes {
            if snippet.includeWindowTitles.isEmpty && snippet.includeWindowTitleRegexes.isEmpty {
                snippet.includeWindowTitles = group.includeWindowTitles
                snippet.includeWindowTitleRegexes = group.includeWindowTitleRegexes
            } else {
                let layer = FoldedWindowTitleIncludeLayer(
                    literals: group.includeWindowTitles,
                    regexes: group.includeWindowTitleRegexes
                )
                snippet.foldedGroupIncludeWindowTitleLayers.append(layer)
                if snippet.foldedGroupIncludeWindowTitleLayers.count == 1 {
                    if !group.includeWindowTitles.isEmpty {
                        snippet.foldedGroupIncludeWindowTitles = group.includeWindowTitles
                    }
                    if !group.includeWindowTitleRegexes.isEmpty {
                        snippet.foldedGroupIncludeWindowTitleRegexes = group.includeWindowTitleRegexes
                    }
                }
            }
        }

        for blockedURL in group.excludeURLs
        where !snippet.excludeURLs.contains(where: { $0.caseInsensitiveCompare(blockedURL) == .orderedSame }) {
            snippet.excludeURLs.append(blockedURL)
        }

        if !group.includeURLs.isEmpty {
            if snippet.includeURLs.isEmpty {
                snippet.includeURLs = group.includeURLs
            } else {
                snippet.foldedGroupIncludeURLLayers.append(group.includeURLs)
                if snippet.foldedGroupIncludeURLLayers.count == 1 {
                    snippet.foldedGroupIncludeURLs = group.includeURLs
                }
            }
        }

        for blockedExec in group.excludeExecPatterns
        where !snippet.excludeExecPatterns.contains(blockedExec) {
            snippet.excludeExecPatterns.append(blockedExec)
        }

        if !group.includeExecPatterns.isEmpty {
            if snippet.includeExecPatterns.isEmpty {
                snippet.includeExecPatterns = group.includeExecPatterns
            } else {
                snippet.foldedGroupIncludeExecPatternLayers.append(group.includeExecPatterns)
                if snippet.foldedGroupIncludeExecPatternLayers.count == 1 {
                    snippet.foldedGroupIncludeExecPatterns = group.includeExecPatterns
                }
            }
        }
    }

    public func loadGroups() -> [SnippetGroup] {
        loadGroupsWithRevision().groups
    }

    /// The library and the revision that identifies it, read together.
    ///
    /// Two separate calls would be a race: a save landing between them pairs a new revision
    /// with the old groups, and a cache keyed on that would serve the old library forever.
    public func loadGroupsWithRevision() -> (groups: [SnippetGroup], revision: UInt64) {
        lock.lock()
        let primary: [SnippetGroup]
        let revision: UInt64
        let coordinator = _mountCoordinator
        let subscriptionManager = _remoteSubscriptionManager
        if let cached = _cachedGroups {
            primary = cached
            revision = _libraryRevision
        } else {
            let loaded = loadGroupsUnlocked()
            // Init leaves the cache nil on a hard failure. Caching the `[]` this
            // returns would publish that empty library on the first read.
            if hardFailure() == nil {
                _cachedGroups = loaded
            }
            primary = loaded
            revision = _libraryRevision
        }
        lock.unlock()

        if coordinator == nil && subscriptionManager == nil {
            return (primary, revision)
        }
        return (
            primary + Self.secondaryGroups(
                mountCoordinator: coordinator,
                subscriptionManager: subscriptionManager
            ),
            revision
        )
    }

    /// Returns only the primary store's own groups without any secondary mounted groups.
    public func loadPrimaryGroups() -> [SnippetGroup] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = _cachedGroups {
            return cached
        }
        let loaded = loadGroupsUnlocked()
        if hardFailure() == nil {
            _cachedGroups = loaded
        }
        return loaded
    }

    /// Monotonic counter identifying the in-memory library. Changes on every load, save,
    /// external reload and relocation.
    public var libraryRevision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _libraryRevision
    }

    struct Loaded {
        var groups: [SnippetGroup] = []
        var digest: FileDigest = .absent
        var fileDigests: [String: FileDigest] = [:]
        var failedFiles: [String] = []
        var hasUnreadableOrPartialFiles = false
        var loadIssue: LoadIssue?
        var blocked: SaveOutcome?
        /// §0.3: set when the bytes on disk could not be turned into a library.
        var hardFailure: SaveOutcome?
        var conflicts: [ConflictVersion] = []
        var fileWasPresent = false
        /// True when we actually produced a trustworthy library (including a
        /// legitimately empty one).
        var decodeSucceeded = false
        /// The bytes were zero length or only whitespace: an empty library, but not
        /// evidence that the user's secrets are orphans.
        var isBlank = false
    }

    func loadGroupsUnlocked() -> [SnippetGroup] {
        loadGroupsUnlockedReportingTrust().groups
    }

    /// `loadGroupsUnlocked()` plus whether the returned groups may become the cache.
    ///
    /// `trustworthy` is false whenever the groups are a stand-in rather than the file's content:
    /// a hard failure, an absent file that is expected to arrive, or a blank file (since #237 a
    /// blank file is not an empty library — it latches a save block and must not become `[]`
    /// in the cache, where orphan cleanup and listeners would read it as a deliberate wipe).
    func loadGroupsUnlockedReportingTrust() -> (groups: [SnippetGroup], trustworthy: Bool) {
        let loaded = Self.loadFrom(
            Location(libraryLocation: libraryLocation, expectsExistingLibrary: expectsExistingLibrary),
            backups: backups
        )
        recordLoadedDigest(loaded)
        // `lock` is held by our callers, so store without notifying.
        storePendingConflicts(loaded.conflicts)
        if let issue = loaded.loadIssue { _lastLoadIssue = issue }

        guard loaded.fileWasPresent else {
            // §0.3: nothing on disk. When the user pointed us at an existing
            // library (iCloud / Link) the file is expected to arrive later — do
            // NOT seed defaults over it, and keep whatever we already had.
            if expectsExistingLibrary {
                saveBlockLock.lock()
                _saveBlocked = loaded.blocked
                saveBlockLock.unlock()
                if Self.isPotentiallyMaterializing(fileURL) {
                    scheduleMaterializationReload()
                }
                return (_cachedGroups ?? [], false)
            }
            // First run on a local store. This is the only remaining auto-write
            // and it cannot destroy anything: there is no file to destroy.
            let defaults = Self.sanitizeGroups(
                [SnippetGroup(name: SnippetDocument.defaultGroupName, snippets: defaultSnippets())]
            )
            // The app still publishes examples on first launch. A caller that passes
            // `persistAbsentLibrarySeed: false` keeps them in memory until its own save,
            // so a rejected mutation does not leave a file behind.
            guard persistAbsentLibrarySeed else { return (defaults, true) }
            _ = writeGroupsToDisk(defaults, force: true)
            return (defaults, true)
        }

        if let hard = loaded.hardFailure {
            // §0.3: the old code wrote 4 demo snippets here with `force: true`,
            // bypassing the digest and block guards and syncing the replacement
            // to every other device. Now: back the file up, latch a hard failure
            // so every save is refused, and hand back the last-known state
            // WITHOUT persisting anything.
            saveBlockLock.lock()
            _hardFailure = hard
            _saveBlocked = hard
            saveBlockLock.unlock()
            DevTypeLog.store.error(
                "[Store] Library \(DevTypeLog.publicPathMetadata(self.fileURL.path), privacy: .public) is unreadable; saves are blocked until this is resolved."
            )
            return (_cachedGroups ?? [], false)
        }

        saveBlockLock.lock()
        _saveBlocked = loaded.blocked
        if loaded.decodeSucceeded { _hardFailure = nil }
        saveBlockLock.unlock()
        let resultGroups = isSecondaryMount ? Self.stripSecrets(from: loaded.groups) : loaded.groups
        if loaded.decodeSucceeded && loaded.conflicts.isEmpty && loaded.blocked == nil {
            baseSnapshots.save(groups: resultGroups, for: fileURL)
        }
        return (resultGroups, loaded.decodeSucceeded)
    }

    /// Decodes versioned `SnippetDocument`, v1 `snippets` envelope, or legacy bare `[SnippetModel]` arrays.
    public static func decodeSnippets(from data: Data) throws -> [SnippetModel] {
        try decodeDocument(from: data).snippets
    }

    public static func decodeDocument(from data: Data) throws -> SnippetDocument {
        let decoder = JSONDecoder()
        // Every current envelope is a JSON object, and an object can never decode as the legacy
        // bare `[SnippetModel]` array; skip that doomed full parse when the payload opens with `{`.
        if firstNonWhitespaceByte(in: data) != UInt8(ascii: "{"),
           let legacySnippets = try? decoder.decode([SnippetModel].self, from: data) {
            let document = SnippetDocument(snippets: legacySnippets)
            guard document.hasUniqueSecretIDs else {
                throw DecodingError.dataCorrupted(.init(codingPath: [],
                    debugDescription: "Secret identifiers must be unique and distinct from snippet identifiers."))
            }
            return document
        }
        return try decoder.decode(SnippetDocument.self, from: data)
    }

    /// First byte that is not JSON whitespace (space, tab, LF, CR), or nil for a blank payload.
    static func firstNonWhitespaceByte(in data: Data) -> UInt8? {
        data.first { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }
    }
}
