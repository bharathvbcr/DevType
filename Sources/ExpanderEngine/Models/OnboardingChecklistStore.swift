import Foundation

/// Persists first-run Getting Started checklist milestones and dismissal state locally in
/// `UserDefaults` so dismissing or completing items survives restarts without modifying the
/// synced snippet library file.
public final class OnboardingChecklistStore {
    public static let shared = OnboardingChecklistStore()

    public static let didChangeNotification = Notification.Name("devtype.onboarding.checklist.didChange")

    public static let dismissedDefaultsKey = "devtype.onboarding.checklist.dismissed"
    public static let liveExpansionDoneDefaultsKey = "devtype.onboarding.checklist.liveExpansionDone"
    public static let liveExpansionInSetupDefaultsKey = "devtype.onboarding.checklist.liveExpansionInSetup"
    public static let customSnippetDoneDefaultsKey = "devtype.onboarding.checklist.customSnippetDone"
    public static let searchPaletteDoneDefaultsKey = "devtype.onboarding.checklist.searchPaletteDone"
    public static let aiTransformDoneDefaultsKey = "devtype.onboarding.checklist.aiTransformDone"
    public static let aiTransformInSetupDefaultsKey = "devtype.onboarding.checklist.aiTransformInSetup"
    public static let secretVaultConfiguredDefaultsKey = "devtype.onboarding.checklist.secretVaultConfigured"
    public static let secretVaultInSetupDefaultsKey = "devtype.onboarding.checklist.secretVaultInSetup"

    public static let totalMilestoneCount = 5

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()

    public init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
    }

    public var isDismissed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.dismissedDefaultsKey)
    }

    public var isLiveExpansionCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.liveExpansionDoneDefaultsKey)
    }

    public var isLiveExpansionCompletedInSetup: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.liveExpansionInSetupDefaultsKey)
    }

    public var isCustomSnippetCreated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.customSnippetDoneDefaultsKey)
    }

    public var isSearchPaletteOpened: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.searchPaletteDoneDefaultsKey)
    }

    public var isAITransformCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.aiTransformDoneDefaultsKey)
    }

    public var isAITransformCompletedInSetup: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.aiTransformInSetupDefaultsKey)
    }

    public var isSecretVaultConfigured: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.secretVaultConfiguredDefaultsKey)
    }

    public var isSecretVaultConfiguredInSetup: Bool {
        lock.lock()
        defer { lock.unlock() }
        return defaults.bool(forKey: Self.secretVaultInSetupDefaultsKey)
    }

    public var completedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        var count = 0
        if defaults.bool(forKey: Self.liveExpansionDoneDefaultsKey) { count += 1 }
        if defaults.bool(forKey: Self.customSnippetDoneDefaultsKey) { count += 1 }
        if defaults.bool(forKey: Self.searchPaletteDoneDefaultsKey) { count += 1 }
        if defaults.bool(forKey: Self.aiTransformDoneDefaultsKey) { count += 1 }
        if defaults.bool(forKey: Self.secretVaultConfiguredDefaultsKey) { count += 1 }
        return count
    }

    public var shouldShowChecklist: Bool {
        !isDismissed
    }

    public func markLiveExpansionCompleted(inSetup: Bool = false) {
        setFlagWithInSetupIfNeeded(
            doneKey: Self.liveExpansionDoneDefaultsKey,
            inSetupKey: Self.liveExpansionInSetupDefaultsKey,
            inSetup: inSetup
        )
    }

    public func markCustomSnippetCreated() {
        setFlagIfNeeded(Self.customSnippetDoneDefaultsKey)
    }

    public func markSearchPaletteOpened() {
        setFlagIfNeeded(Self.searchPaletteDoneDefaultsKey)
    }

    public func markAITransformCompleted(inSetup: Bool = false) {
        setFlagWithInSetupIfNeeded(
            doneKey: Self.aiTransformDoneDefaultsKey,
            inSetupKey: Self.aiTransformInSetupDefaultsKey,
            inSetup: inSetup
        )
    }

    public func markSecretVaultConfigured(inSetup: Bool = false) {
        setFlagWithInSetupIfNeeded(
            doneKey: Self.secretVaultConfiguredDefaultsKey,
            inSetupKey: Self.secretVaultInSetupDefaultsKey,
            inSetup: inSetup
        )
    }

    public func dismiss() {
        setFlagIfNeeded(Self.dismissedDefaultsKey)
    }

    public func reset() {
        lock.lock()
        defaults.removeObject(forKey: Self.dismissedDefaultsKey)
        defaults.removeObject(forKey: Self.liveExpansionDoneDefaultsKey)
        defaults.removeObject(forKey: Self.liveExpansionInSetupDefaultsKey)
        defaults.removeObject(forKey: Self.customSnippetDoneDefaultsKey)
        defaults.removeObject(forKey: Self.searchPaletteDoneDefaultsKey)
        defaults.removeObject(forKey: Self.aiTransformDoneDefaultsKey)
        defaults.removeObject(forKey: Self.aiTransformInSetupDefaultsKey)
        defaults.removeObject(forKey: Self.secretVaultConfiguredDefaultsKey)
        defaults.removeObject(forKey: Self.secretVaultInSetupDefaultsKey)
        lock.unlock()
        postDidChange()
    }

    private func setFlagWithInSetupIfNeeded(
        doneKey: String,
        inSetupKey: String,
        inSetup: Bool
    ) {
        var changed = false
        lock.lock()
        if !defaults.bool(forKey: doneKey) {
            defaults.set(true, forKey: doneKey)
            changed = true
        }
        if inSetup && !defaults.bool(forKey: inSetupKey) {
            defaults.set(true, forKey: inSetupKey)
            changed = true
        }
        lock.unlock()
        if changed {
            postDidChange()
        }
    }

    private func setFlagIfNeeded(_ key: String) {
        var changed = false
        lock.lock()
        if !defaults.bool(forKey: key) {
            defaults.set(true, forKey: key)
            changed = true
        }
        lock.unlock()
        if changed {
            postDidChange()
        }
    }

    private func postDidChange() {
        if Thread.isMainThread {
            notificationCenter.post(name: Self.didChangeNotification, object: self)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.notificationCenter.post(name: Self.didChangeNotification, object: self)
            }
        }
    }
}

/// Selects live starter triggers from `SnippetStore` so onboarding, Home, and `TestExpansionLab`
/// always reference real triggers present in the user's library.
public enum StarterTriggers {
    /// Preferred display order for seeded starter snippets.
    public static let preferredOrder: [String] = [":hello", ":tdate", ":eml", ":func"]

    /// Returns up to `limit` enabled, typed-trigger-expandable snippets with non-empty keywords,
    /// prioritizing seeded starter triggers in `preferredOrder` and preserving store order for
    /// any remaining snippets.
    public static func select(from snippets: [SnippetModel], limit: Int = 4) -> [SnippetModel] {
        guard limit > 0 else { return [] }
        let eligible = snippets.filter {
            $0.enabled && $0.isTypedTriggerExpandable && !$0.triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !eligible.isEmpty else { return [] }

        var result: [SnippetModel] = []
        var usedIDs = Set<UUID>()

        for keyword in preferredOrder {
            if result.count >= limit { break }
            if let match = eligible.first(where: {
                !usedIDs.contains($0.id) && $0.triggerKeyword.caseInsensitiveCompare(keyword) == .orderedSame
            }) {
                result.append(match)
                usedIDs.insert(match.id)
            }
        }

        for snippet in eligible {
            if result.count >= limit { break }
            if !usedIDs.contains(snippet.id) {
                result.append(snippet)
                usedIDs.insert(snippet.id)
            }
        }

        return result
    }

    /// Returns the first starter trigger keyword available in `snippets`, or `nil` if none exist.
    public static func firstTrigger(from snippets: [SnippetModel]) -> String? {
        select(from: snippets, limit: 1).first?.triggerKeyword
    }

    /// Picks a real snippet from `snippets` for `TestExpansionLab`, preferring an enabled,
    /// non-secret, non-fill-in starter snippet from `SnippetStore` instead of a synthetic `:test`.
    public static func preferredLabSnippet(
        from snippets: [SnippetModel],
        defaults: [SnippetModel]
    ) -> SnippetModel {
        let lookup = NestedSnippetResolver(snippets: snippets).lookup
        let candidates = select(from: snippets, limit: snippets.count)
        if let ready = candidates.first(where: { candidate in
            !candidate.isImageSnippet && !MacroRenderer.expand(
                content: candidate.replacementText,
                lookup: lookup
            ).needsFillIn
        }) {
            return ready
        }
        if let anyStarter = candidates.first(where: { !$0.isImageSnippet }) {
            return anyStarter
        }
        if let seeded = select(from: defaults, limit: 1).first {
            return seeded
        }
        return SnippetModel(
            title: "Greeting Template",
            triggerKeyword: ":hello",
            replacementText: "Hello, thanks for reaching out!"
        )
    }
}
