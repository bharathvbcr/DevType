import Foundation

/// Global filtering mode controlling whether expansion runs everywhere except disabled apps
/// (`.allExcept`) or only in explicitly enabled listed apps (`.onlyListed`).
public enum AppFilterMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Expand in all apps except those whose rule sets `enabled == false`.
    case allExcept
    /// Expand only in listed apps whose rule sets `enabled == true`.
    case onlyListed
}

/// Per-application writing-style learning policy controlling whether DevType captures
/// vocabulary or phrasing habits from an application.
public enum AppStyleLearningPolicy: String, Codable, CaseIterable, Equatable, Sendable {
    /// Inherit the global Writing Memory setting (paused when global learning is paused).
    case inherit
    /// Temporarily pause habit learning in this application while still allowing expansion.
    case pause
    /// Permanently mute habit learning and style adaptation in this application.
    case mute
}

/// Per-application policy controlling whether AI transforms may send text to cloud backends.
public enum AIEgressPolicy: String, Codable, CaseIterable, Equatable, Sendable {
    /// Inherit built-in safety defaults (password managers, terminals, and sensitive banking/medical
    /// browser domains default to `.localOnly`; other apps allow the configured AI backend).
    case inherit
    /// Explicitly allow cloud AI backends for this app (overrides built-in `.localOnly` defaults).
    case allowCloud
    /// Restrict AI transforms to on-device backends only; block external cloud egress.
    case localOnly
    /// Block all AI transforms in this app.
    case blockAI
}

/// Consolidated per-application rule combining enablement, optional trigger/delimiter override,
/// optional text-injection delivery override, optional AI intent/action-ranking overrides,
/// optional per-app writing-style preferences, and optional AI cloud egress policy.
public struct AppRule: Codable, Equatable, Sendable {
    /// Maximum character length for a per-app tone hint stored in `app-rules.json`.
    public static let maximumStyleToneHintLength = 80

    /// Whether expansion is enabled in this application.
    /// In `.allExcept` mode, `false` mutes/blocks the app.
    /// In `.onlyListed` mode, `true` allows the app.
    public var enabled: Bool
    /// Optional per-app trigger/delimiter policy overriding group and snippet defaults.
    /// `nil` inherits each snippet/group's own `ExpansionPolicy`.
    public var expansionPolicy: ExpansionPolicy?
    /// Optional per-app delivery override. `nil` inherits the global `AppInjectionPolicy`.
    public var injectionPolicy: AppInjectionPolicy?
    /// Optional per-app writing-surface intent override shared across Voice and AI transforms.
    public var aiIntentProfile: AppIntentProfile?
    /// Optional per-app built-in AI action ranking override for `AIActionPanel`.
    public var aiActionOrderOverride: [AITransformKind]?
    /// Optional per-app writing-style learning policy. `nil` behaves as `.inherit`.
    public var styleLearningPolicy: AppStyleLearningPolicy?
    /// Optional per-app tone hint (e.g. "concise and casual" for chat, "formal" for email).
    public var styleToneHint: String?
    /// Optional per-app AI egress policy. `nil` (or `.inherit`) inherits built-in safety defaults.
    public var aiEgressPolicy: AIEgressPolicy?

    public init(
        enabled: Bool = true,
        expansionPolicy: ExpansionPolicy? = nil,
        injectionPolicy: AppInjectionPolicy? = nil,
        aiIntentProfile: AppIntentProfile? = nil,
        aiActionOrderOverride: [AITransformKind]? = nil,
        styleLearningPolicy: AppStyleLearningPolicy? = nil,
        styleToneHint: String? = nil,
        aiEgressPolicy: AIEgressPolicy? = nil
    ) {
        self.enabled = enabled
        self.expansionPolicy = expansionPolicy
        self.injectionPolicy = injectionPolicy?.sanitized()
        self.aiIntentProfile = aiIntentProfile
        self.aiActionOrderOverride = Self.sanitizeActionOrder(aiActionOrderOverride)
        self.styleLearningPolicy = styleLearningPolicy
        self.styleToneHint = Self.sanitizedToneHint(styleToneHint)
        self.aiEgressPolicy = aiEgressPolicy
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case expansionPolicy
        case injectionPolicy
        case aiIntentProfile
        case aiActionOrderOverride
        case styleLearningPolicy
        case styleToneHint
        case aiEgressPolicy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        expansionPolicy = try container.decodeIfPresent(ExpansionPolicy.self, forKey: .expansionPolicy)
        injectionPolicy = try container.decodeIfPresent(AppInjectionPolicy.self, forKey: .injectionPolicy)?.sanitized()
        // A newer build may write values this one does not know. Failing the decode would drop every
        // rule in the file, so an unknown preference falls back to inheriting, and an unknown privacy
        // policy falls back to its strictest choice.
        aiIntentProfile = try container.decodeIfPresent(String.self, forKey: .aiIntentProfile)
            .flatMap(AppIntentProfile.init(rawValue:))
        let rawOrder = try container.decodeIfPresent([String].self, forKey: .aiActionOrderOverride)
        aiActionOrderOverride = Self.sanitizeActionOrder(rawOrder?.compactMap(AITransformKind.init(rawValue:)))
        styleLearningPolicy = try container.decodeIfPresent(String.self, forKey: .styleLearningPolicy)
            .map { AppStyleLearningPolicy(rawValue: $0) ?? .mute }
        let rawToneHint = try container.decodeIfPresent(String.self, forKey: .styleToneHint)
        styleToneHint = Self.sanitizedToneHint(rawToneHint)
        aiEgressPolicy = try container.decodeIfPresent(String.self, forKey: .aiEgressPolicy)
            .map { AIEgressPolicy(rawValue: $0) ?? .blockAI }
    }

    var hasStyleOverride: Bool {
        (styleLearningPolicy != nil && styleLearningPolicy != .inherit) || styleToneHint != nil
    }

    var hasOverrides: Bool {
        expansionPolicy != nil
            || injectionPolicy != nil
            || aiIntentProfile != nil
            || aiActionOrderOverride != nil
            || hasStyleOverride
            || hasExplicitAIEgressPolicy
    }

    private static func sanitizedToneHint(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maximumStyleToneHintLength {
            return collapsed
        }
        return String(collapsed.prefix(maximumStyleToneHintLength))
    }

    func sanitized() -> AppRule {
        AppRule(
            enabled: enabled,
            expansionPolicy: expansionPolicy,
            injectionPolicy: injectionPolicy?.sanitized(),
            aiIntentProfile: aiIntentProfile,
            aiActionOrderOverride: Self.sanitizeActionOrder(aiActionOrderOverride),
            styleLearningPolicy: styleLearningPolicy == .inherit ? nil : styleLearningPolicy,
            styleToneHint: styleToneHint,
            aiEgressPolicy: aiEgressPolicy
        )
    }

    var hasExplicitAIEgressPolicy: Bool {
        guard let aiEgressPolicy else { return false }
        return aiEgressPolicy != .inherit
    }

    private static func sanitizeActionOrder(_ order: [AITransformKind]?) -> [AITransformKind]? {
        guard let order else { return nil }
        var seen = Set<AITransformKind>()
        let cleaned = order.filter { kind in
            kind != .custom && seen.insert(kind).inserted
        }
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// Contextual global rule matching optional application bundle ID, browser URL pattern,
/// and/or window-title pattern, carrying an `AppRule` payload for enablement, expansion,
/// injection delivery, and AI egress overrides.
public struct AppContextRule: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// Optional canonical application bundle ID (e.g. `com.google.Chrome`). `nil` matches any app.
    public var bundleID: String?
    /// Optional URL pattern evaluated with `ScopePatternMatcher.matchesURL`.
    public var urlPattern: String?
    /// Optional window-title pattern evaluated with `ScopePatternMatcher.matchesWindowTitle`
    /// (substring, glob, or `regex:` via `LinearRegex`).
    public var windowTitlePattern: String?
    /// Policy payload applied when this context rule matches.
    public var rule: AppRule

    public init(
        id: UUID = UUID(),
        bundleID: String? = nil,
        urlPattern: String? = nil,
        windowTitlePattern: String? = nil,
        rule: AppRule = AppRule()
    ) {
        self.id = id
        self.bundleID = bundleID.flatMap(AppRuleStore.normalizeBundleID)
        self.urlPattern = Self.normalizedPattern(urlPattern)
        self.windowTitlePattern = Self.normalizedPattern(windowTitlePattern)
        self.rule = rule.sanitized()
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case bundleID
        case urlPattern
        case windowTitlePattern
        case rule
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let rawBundleID = try container.decodeIfPresent(String.self, forKey: .bundleID)
        bundleID = rawBundleID.flatMap(AppRuleStore.normalizeBundleID)
        urlPattern = Self.normalizedPattern(
            try container.decodeIfPresent(String.self, forKey: .urlPattern)
        )
        windowTitlePattern = Self.normalizedPattern(
            try container.decodeIfPresent(String.self, forKey: .windowTitlePattern)
        )
        rule = (try container.decodeIfPresent(AppRule.self, forKey: .rule) ?? AppRule()).sanitized()
    }

    /// True when the rule specifies no `bundleID`, no `urlPattern`, and no `windowTitlePattern`.
    public var isEmpty: Bool {
        bundleID == nil && urlPattern == nil && windowTitlePattern == nil
    }

    public var hasURLPattern: Bool {
        urlPattern != nil
    }

    public var hasWindowTitlePattern: Bool {
        windowTitlePattern != nil
    }

    /// Deterministic specificity rank: more constrained matchers take precedence over broader ones,
    /// with dimension weights (`urlPattern` > `windowTitlePattern` > `bundleID`).
    var specificityRank: (constraintCount: Int, dimensionWeight: Int) {
        let hasBundle = bundleID != nil
        let hasURL = urlPattern != nil
        let hasTitle = windowTitlePattern != nil
        let count = (hasBundle ? 1 : 0) + (hasURL ? 1 : 0) + (hasTitle ? 1 : 0)
        let weight = (hasURL ? 4 : 0) + (hasTitle ? 2 : 0) + (hasBundle ? 1 : 0)
        return (count, weight)
    }

    func sanitized() -> AppContextRule {
        AppContextRule(
            id: id,
            bundleID: bundleID,
            urlPattern: urlPattern,
            windowTitlePattern: windowTitlePattern,
            rule: rule.sanitized()
        )
    }

    private static func normalizedPattern(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// What the app rules say about expansion in one window, given what is known about it.
public enum AppRuleBlockVerdict: Equatable, Sendable {
    /// No rule that could apply here blocks expansion.
    case allowed
    /// A rule blocks expansion here.
    case blocked
    /// A site or window rule that blocks could apply, but the page address or window title is
    /// unknown. Callers treat this as blocked unless they can find the missing fact first.
    case undetermined
}

/// Portable per-app rules snapshot persisted as `app-rules.json` inside a `.devtype` package
/// or local Application Support directory.
public struct AppRuleSnapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var filterMode: AppFilterMode
    public var globalInjectionPolicy: AppInjectionPolicy
    public var rules: [String: AppRule]
    public var contextRules: [AppContextRule]

    public init(
        version: Int = AppRuleStore.persistenceSchemaVersion,
        filterMode: AppFilterMode = .allExcept,
        globalInjectionPolicy: AppInjectionPolicy = .default,
        rules: [String: AppRule] = [:],
        contextRules: [AppContextRule] = []
    ) {
        self.version = version
        self.filterMode = filterMode
        self.globalInjectionPolicy = globalInjectionPolicy.sanitized()
        self.rules = rules
        self.contextRules = contextRules
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case filterMode
        case globalInjectionPolicy
        case rules
        case contextRules
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version)
            ?? AppRuleStore.persistenceSchemaVersion
        filterMode = try container.decodeIfPresent(AppFilterMode.self, forKey: .filterMode) ?? .allExcept
        globalInjectionPolicy = (
            try container.decodeIfPresent(AppInjectionPolicy.self, forKey: .globalInjectionPolicy)
                ?? .default
        ).sanitized()
        rules = try container.decodeIfPresent([String: AppRule].self, forKey: .rules) ?? [:]
        contextRules = try container.decodeIfPresent([AppContextRule].self, forKey: .contextRules) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(filterMode, forKey: .filterMode)
        try container.encode(globalInjectionPolicy, forKey: .globalInjectionPolicy)
        try container.encode(rules, forKey: .rules)
        if !contextRules.isEmpty {
            try container.encode(contextRules, forKey: .contextRules)
        }
    }
}

/// Unified store for global app filtering mode, global delivery defaults, per-app enablement,
/// per-app trigger (`ExpansionPolicy`) overrides, and per-app delivery (`AppInjectionPolicy`)
/// overrides, persisted as `app-rules.json`.
public final class AppRuleStore: @unchecked Sendable {
    public static let shared = AppRuleStore()
    public static let persistenceFileName = LibraryPackage.appRulesFileName
    public static let persistenceSchemaVersion = 1

    private let explicitFileURL: URL?
    /// Where `app-rules.json` lives whenever the library is not a `.devtype` package.
    private let localDirectory: URL
    private var adoptedDirectory: URL?
    private let lock = NSLock()
    /// Serializes disk persistence so write order equals mutation order.
    private let persistenceQueue = DispatchQueue(label: "devtype.apprulestore.persist", qos: .utility)
    private struct CompiledContextRule {
        let contextRule: AppContextRule
        let index: Int
        let specificity: (constraintCount: Int, dimensionWeight: Int)
        let windowTitleRegex: LinearRegex?
        let windowTitleRegexInvalid: Bool

        init(contextRule: AppContextRule, index: Int) {
            self.contextRule = contextRule
            self.index = index
            self.specificity = contextRule.specificityRank
            if let pattern = contextRule.windowTitlePattern,
               pattern.lowercased().hasPrefix(ScopePatternMatcher.regexPrefix) {
                let source = String(pattern.dropFirst(ScopePatternMatcher.regexPrefix.count))
                if !source.isEmpty,
                   case .success(let regex) = LinearRegex.compile(pattern: source, caseInsensitive: true) {
                    self.windowTitleRegex = regex
                    self.windowTitleRegexInvalid = false
                } else {
                    self.windowTitleRegex = nil
                    self.windowTitleRegexInvalid = true
                }
            } else {
                self.windowTitleRegex = nil
                self.windowTitleRegexInvalid = false
            }
        }

        enum MatchResult {
            case matches
            case doesNotMatch
            /// The page address or window title the rule needs is unknown.
            case unknown
        }

        func matches(bundleID: String?, windowTitle: String?, browserURL: String?) -> Bool {
            evaluate(bundleID: bundleID, windowTitle: windowTitle, browserURL: browserURL) == .matches
        }

        /// A `nil` title or URL means "not known"; an empty title means the window has none.
        /// An app that is not a supported browser has no page, so a URL rule never matches it.
        func evaluate(
            bundleID: String?,
            windowTitle: String?,
            browserURL: String?,
            pageHost: String? = nil
        ) -> MatchResult {
            if let requiredBundle = contextRule.bundleID {
                guard let bundleID,
                      !bundleID.isEmpty,
                      ScopePatternMatcher.matchesBundleID(bundleID, rule: requiredBundle) else {
                    return .doesNotMatch
                }
            }
            let url = evaluateURL(bundleID: bundleID, browserURL: browserURL, pageHost: pageHost)
            let title = evaluateTitle(windowTitle)
            if url == .doesNotMatch || title == .doesNotMatch { return .doesNotMatch }
            if url == .unknown || title == .unknown { return .unknown }
            return .matches
        }

        private func evaluateURL(bundleID: String?, browserURL: String?, pageHost: String?) -> MatchResult {
            guard let requiredURL = contextRule.urlPattern else { return .matches }
            if let browserURL, !browserURL.isEmpty {
                return ScopePatternMatcher.matchesURL(browserURL, pattern: requiredURL) ? .matches : .doesNotMatch
            }
            if let pageHost, !pageHost.isEmpty {
                if ScopePatternMatcher.matchesURL(pageHost, pattern: requiredURL) { return .matches }
                // Only the host is known. A pattern with a path or a scheme may still match the page.
                let withoutScheme = requiredURL.range(of: "://").map { String(requiredURL[$0.upperBound...]) }
                    ?? requiredURL
                guard let hostPattern = withoutScheme.split(separator: "/", omittingEmptySubsequences: false).first,
                      ScopePatternMatcher.matchesURL(pageHost, pattern: String(hostPattern)) else {
                    return .doesNotMatch
                }
                return .unknown
            }
            return BrowserURLBridge.resolutionStrategy(for: bundleID) == .unsupported ? .doesNotMatch : .unknown
        }

        private func evaluateTitle(_ windowTitle: String?) -> MatchResult {
            guard let requiredTitle = contextRule.windowTitlePattern else { return .matches }
            if windowTitleRegexInvalid { return .doesNotMatch }
            guard let windowTitle else { return .unknown }
            guard !windowTitle.isEmpty else { return .doesNotMatch }
            let matched = windowTitleRegex.map {
                ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
            } ?? ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: requiredTitle)
            return matched ? .matches : .doesNotMatch
        }
    }

    private var document: AppRuleSnapshot {
        didSet {
            compiledContextRules = Self.compileContextRules(document.contextRules)
        }
    }

    private var compiledContextRules: [CompiledContextRule] = []
    private var listeners: [() -> Void] = []
    private var watcher: StoreWatching?

    /// Test seam: replaces the disk persistence step so ordering properties can be observed.
    var persistOverride: ((_ data: Data, _ fileURL: URL) -> Void)?

    /// Test seam: supplies DevType's own bundle identifier for self-exclusion checks.
    var selfBundleIdentifierProvider: () -> String? = { Bundle.main.bundleIdentifier }

    /// Ceiling on the synchronous wait for a rule write (mirrors `AppMuteStore.persistTimeout`).
    static let persistTimeout: TimeInterval = 2.0

    public init(
        fileURL: URL? = nil,
        localDirectory: URL = SupportDirectory.devType,
        selfBundleIdentifierProvider: (() -> String?)? = nil
    ) {
        self.localDirectory = localDirectory
        if let selfBundleIdentifierProvider {
            self.selfBundleIdentifierProvider = selfBundleIdentifierProvider
        }
        if let fileURL {
            let parent = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            self.explicitFileURL = fileURL
        } else {
            self.explicitFileURL = nil
        }

        let initialURL = explicitFileURL
            ?? Self.defaultDirectory(localDirectory: localDirectory)
            .appendingPathComponent(LibraryPackage.appRulesFileName)
        if explicitFileURL == nil {
            try? FileManager.default.createDirectory(
                at: initialURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }

        if let existing = Self.loadSnapshotFromDisk(fileURL: initialURL) {
            document = Self.sanitizeSnapshot(existing, excludingSelf: self.selfBundleIdentifierProvider)
        } else if let migrated = Self.migrateLegacySidecarsIfPresent(
            targetFileURL: initialURL,
            fallbackLocalDirectory: explicitFileURL == nil ? localDirectory : nil,
            selfBundleIdentifierProvider: self.selfBundleIdentifierProvider
        ) {
            document = migrated
        } else {
            document = AppRuleSnapshot()
        }
        compiledContextRules = Self.compileContextRules(document.contextRules)
    }

    deinit {
        watcher?.stop()
    }

    public var activeFileURL: URL {
        resolvedFileURL()
    }

    private func defaultDirectory() -> URL {
        Self.defaultDirectory(localDirectory: localDirectory)
    }

    private static func defaultDirectory(localDirectory: URL) -> URL {
        if let active = SnippetStore.activeLibraryDirectory, LibraryPackage.isPackageURL(active) {
            return active
        }
        return localDirectory
    }

    /// True while app rules are read from and written to a `.devtype` package.
    public var isFollowingLibraryPackage: Bool {
        explicitFileURL == nil && LibraryPackage.isPackageURL(resolvedFileURL().deletingLastPathComponent())
    }

    private func resolvedFileURL() -> URL {
        lock.lock()
        let pinned = explicitFileURL
        let adopted = adoptedDirectory
        lock.unlock()

        if let pinned { return pinned }
        if let adopted {
            return adopted.appendingPathComponent(LibraryPackage.appRulesFileName)
        }
        return defaultDirectory().appendingPathComponent(LibraryPackage.appRulesFileName)
    }

    /// Returns app rules to `localDirectory` when leaving a `.devtype` package.
    public func releaseLibraryPackage() {
        guard isFollowingLibraryPackage else { return }
        adoptLibraryDirectory(localDirectory, migrateExisting: true)
    }

    /// Switches the active rule store to `directory` (a `.devtype` package or local support dir).
    public func adoptLibraryDirectory(_ directory: URL, migrateExisting: Bool = true) {
        lock.lock()
        guard explicitFileURL == nil else {
            lock.unlock()
            return
        }
        let targetURL = directory.appendingPathComponent(LibraryPackage.appRulesFileName)
        adoptedDirectory = directory
        let currentSnapshot = document
        let currentListeners = listeners
        let override = persistOverride
        let selfProvider = selfBundleIdentifierProvider
        lock.unlock()

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if migrateExisting {
            let written = DispatchSemaphore(value: 0)
            persistenceQueue.async {
                Self.saveToDisk(currentSnapshot, fileURL: targetURL, override: override)
                written.signal()
            }
            _ = written.wait(timeout: .now() + Self.persistTimeout)
        } else if let loaded = Self.loadSnapshotFromDisk(fileURL: targetURL) {
            let sanitized = Self.sanitizeSnapshot(loaded, excludingSelf: selfProvider)
            let compiled = Self.compileContextRules(sanitized.contextRules)
            lock.lock()
            document = sanitized
            compiledContextRules = compiled
            lock.unlock()
        } else if let migrated = Self.migrateLegacySidecarsIfPresent(
            targetFileURL: targetURL,
            fallbackLocalDirectory: nil,
            selfBundleIdentifierProvider: selfProvider
        ) {
            let compiled = Self.compileContextRules(migrated.contextRules)
            lock.lock()
            document = migrated
            compiledContextRules = compiled
            lock.unlock()
        } else if LibraryPackage.isPackageURL(directory) {
            // Package created before app-rules.json existed and without legacy sidecars:
            // preserve current rules and write them into the package once.
            let written = DispatchSemaphore(value: 0)
            persistenceQueue.async {
                Self.saveToDisk(currentSnapshot, fileURL: targetURL, override: override)
                written.signal()
            }
            _ = written.wait(timeout: .now() + Self.persistTimeout)
        } else {
            lock.lock()
            document = AppRuleSnapshot()
            compiledContextRules = []
            lock.unlock()
        }

        restartWatcherIfNeeded(for: directory)
        currentListeners.forEach { $0() }
    }

    /// Reloads `app-rules.json` from disk through `NSFileCoordinator` and `O_NOFOLLOW`, notifying
    /// listeners on the main thread when the snapshot changed.
    public func reloadFromDisk() {
        let url = resolvedFileURL()
        guard let loaded = Self.loadSnapshotFromDisk(fileURL: url) else {
            return
        }
        let sanitized = sanitizeExcludingSelf(loaded)
        let compiled = Self.compileContextRules(sanitized.contextRules)
        lock.lock()
        let changed = sanitized != document
        if changed {
            document = sanitized
            compiledContextRules = compiled
        }
        let currentListeners = listeners
        lock.unlock()
        if changed {
            if Thread.isMainThread {
                currentListeners.forEach { $0() }
            } else {
                DispatchQueue.main.async {
                    currentListeners.forEach { $0() }
                }
            }
        }
    }

    private func restartWatcherIfNeeded(for directory: URL) {
        lock.lock()
        watcher?.stop()
        if LibraryPackage.isPackageURL(directory) {
            let newWatcher = DirectoryWatcher(directoryURL: directory)
            newWatcher.onChange = { [weak self] in
                self?.reloadFromDisk()
            }
            newWatcher.start()
            watcher = newWatcher
        } else {
            watcher = nil
        }
        lock.unlock()
    }

    public func addListener(_ listener: @escaping () -> Void) {
        lock.lock()
        listeners.append(listener)
        lock.unlock()
    }

    public static func normalizeBundleID(_ bundleID: String) -> String? {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return AXWriteCapabilityStore.canonicalBundleID(trimmed)
    }

    public func isSelfBundleIdentifier(_ bundleID: String) -> Bool {
        Self.isSelfBundleIdentifier(bundleID, provider: selfBundleIdentifierProvider)
    }

    private static func isSelfBundleIdentifier(
        _ bundleID: String,
        provider: () -> String?
    ) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let selfID = provider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selfID.isEmpty else {
            return false
        }
        return trimmed.caseInsensitiveCompare(selfID) == .orderedSame
    }

    // MARK: - Queries

    public func currentSnapshot() -> AppRuleSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return document
    }

    public func filterMode() -> AppFilterMode {
        lock.lock()
        defer { lock.unlock() }
        return document.filterMode
    }

    public func globalInjectionPolicy() -> AppInjectionPolicy {
        lock.lock()
        defer { lock.unlock() }
        return document.globalInjectionPolicy
    }

    public func rule(for bundleID: String) -> AppRule? {
        guard !isSelfBundleIdentifier(bundleID),
              let canonical = Self.normalizeBundleID(bundleID) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return lockedRule(forCanonical: canonical)
    }

    public func allRules() -> [(bundleID: String, rule: AppRule)] {
        lock.lock()
        let snapshot = document.rules
        lock.unlock()
        return snapshot
            .map { (bundleID: $0.key, rule: $0.value) }
            .sorted { $0.bundleID.localizedCaseInsensitiveCompare($1.bundleID) == .orderedAscending }
    }

    public static func validateWindowTitlePattern(_ pattern: String) -> Result<Void, LinearRegexError> {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(ScopePatternMatcher.regexPrefix) else {
            return .success(())
        }
        let source = String(trimmed.dropFirst(ScopePatternMatcher.regexPrefix.count))
        guard !source.isEmpty else {
            return .failure(.emptyPattern)
        }
        switch LinearRegex.compile(pattern: source, caseInsensitive: true) {
        case .success:
            return .success(())
        case .failure(let error):
            return .failure(error)
        }
    }

    private static func compileContextRules(_ rules: [AppContextRule]) -> [CompiledContextRule] {
        rules.enumerated()
            .filter { !$0.element.isEmpty }
            .map { CompiledContextRule(contextRule: $0.element, index: $0.offset) }
            .sorted { lhs, rhs in
                if lhs.specificity.constraintCount != rhs.specificity.constraintCount {
                    return lhs.specificity.constraintCount > rhs.specificity.constraintCount
                }
                if lhs.specificity.dimensionWeight != rhs.specificity.dimensionWeight {
                    return lhs.specificity.dimensionWeight > rhs.specificity.dimensionWeight
                }
                return lhs.index < rhs.index
            }
    }

    public func allContextRules() -> [AppContextRule] {
        lock.lock()
        defer { lock.unlock() }
        return document.contextRules
    }

    public func contextRule(id: UUID) -> AppContextRule? {
        lock.lock()
        defer { lock.unlock() }
        return document.contextRules.first { $0.id == id }
    }

    /// True when at least one stored context rule specifies a `urlPattern` that could apply to
    /// `bundleID` (either targeting all browsers or matching `bundleID`).
    public func hasURLContextRules(for bundleID: String?) -> Bool {
        guard let bundleID,
              !bundleID.isEmpty,
              !isSelfBundleIdentifier(bundleID),
              BrowserURLBridge.resolutionStrategy(for: bundleID) != .unsupported else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        return compiledContextRules.contains { entry in
            guard entry.contextRule.hasURLPattern else { return false }
            guard let requiredBundle = entry.contextRule.bundleID else { return true }
            return ScopePatternMatcher.matchesBundleID(bundleID, rule: requiredBundle)
        }
    }

    /// True when `AppRuleStore` requires active browser URL resolution for `bundleID` given the
    /// current mute verdict. When not muted, any matching URL rule triggers resolution; when muted,
    /// only an `enabled == true` URL rule can lift the mute and therefore requires resolution.
    public func requiresBrowserURLResolution(for bundleID: String?, currentlyMuted: Bool) -> Bool {
        guard let bundleID,
              !bundleID.isEmpty,
              !isSelfBundleIdentifier(bundleID),
              BrowserURLBridge.resolutionStrategy(for: bundleID) != .unsupported else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        return compiledContextRules.contains { entry in
            guard entry.contextRule.hasURLPattern else { return false }
            if currentlyMuted, !entry.contextRule.rule.enabled {
                return false
            }
            guard let requiredBundle = entry.contextRule.bundleID else { return true }
            return ScopePatternMatcher.matchesBundleID(bundleID, rule: requiredBundle)
        }
    }

    /// True when a stored context rule could apply to some window or page of `bundleID`.
    public func hasContextRules(for bundleID: String?) -> Bool {
        let canonical = bundleID.flatMap(Self.normalizeBundleID)
        if let canonical, isSelfBundleIdentifier(canonical) { return false }
        lock.lock()
        defer { lock.unlock() }
        return compiledContextRules.contains { entry in
            entry.evaluate(bundleID: canonical, windowTitle: nil, browserURL: nil) != .doesNotMatch
        }
    }

    /// True when a site or window rule carrying an AI policy could apply to `bundleID`, so an AI
    /// request must find out which page and window it comes from.
    public func hasAIEgressContextRules(for bundleID: String?) -> Bool {
        let canonical = bundleID.flatMap(Self.normalizeBundleID)
        if let canonical, isSelfBundleIdentifier(canonical) { return false }
        lock.lock()
        defer { lock.unlock() }
        return compiledContextRules.contains { entry in
            entry.contextRule.rule.hasExplicitAIEgressPolicy
                && entry.evaluate(bundleID: canonical, windowTitle: nil, browserURL: nil) != .doesNotMatch
        }
    }

    /// True when `bundleID` as a whole is blocked under the active `AppFilterMode`. Site and
    /// window rules are not considered blocking here; ask `isBlocked(_:windowTitle:browserURL:)`
    /// before acting in a particular window. DevType's own bundle ID is never blocked.
    /// Processes without a bundle identifier (`nil`, empty, or whitespace-only) are blocked in
    /// `.onlyListed` (allowlist) mode and allowed in `.allExcept` (denylist) mode.
    public func isBlocked(_ bundleID: String?) -> Bool {
        blockVerdict(for: bundleID, windowTitle: nil, browserURL: nil) == .blocked
    }

    /// True when expansion is blocked for `(bundleID, windowTitle, browserURL)`, or when a rule that
    /// blocks could apply but the title or URL it needs is unknown (`nil`). Pass an empty title for
    /// a window known to have none. DevType's own bundle ID is never blocked.
    public func isBlocked(
        _ bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> Bool {
        blockVerdict(for: bundleID, windowTitle: windowTitle, browserURL: browserURL) != .allowed
    }

    /// Resolves context rules in specificity order before falling back to the base `bundleID` rule
    /// under the active `AppFilterMode`.
    public func blockVerdict(
        for bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> AppRuleBlockVerdict {
        if let bundleID, isSelfBundleIdentifier(bundleID) {
            return .allowed
        }
        guard let bundleID,
              let canonical = Self.normalizeBundleID(bundleID) else {
            return filterMode() == .onlyListed ? .blocked : .allowed
        }
        lock.lock()
        defer { lock.unlock() }
        var couldBeBlocked = false
        for entry in compiledContextRules {
            switch entry.evaluate(bundleID: canonical, windowTitle: windowTitle, browserURL: browserURL) {
            case .doesNotMatch:
                continue
            case .unknown:
                // An allowing rule that only might match cannot lift a block further down.
                if !entry.contextRule.rule.enabled { couldBeBlocked = true }
            case .matches:
                guard entry.contextRule.rule.enabled else { return .blocked }
                return couldBeBlocked ? .undetermined : .allowed
            }
        }
        let base = lockedRule(forCanonical: canonical)
        let baseBlocked: Bool
        switch document.filterMode {
        case .allExcept:
            baseBlocked = base?.enabled == false
        case .onlyListed:
            baseBlocked = base?.enabled != true
        }
        if baseBlocked { return .blocked }
        return couldBeBlocked ? .undetermined : .allowed
    }

    /// True when expansion is allowed in `bundleID` under the active `AppFilterMode`.
    public func isExpansionAllowed(for bundleID: String?) -> Bool {
        !isBlocked(bundleID)
    }

    /// True when expansion is allowed for `(bundleID, windowTitle, browserURL)` under the active
    /// `AppFilterMode`.
    public func isExpansionAllowed(
        for bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> Bool {
        !isBlocked(bundleID, windowTitle: windowTitle, browserURL: browserURL)
    }

    /// Returns the per-app `ExpansionPolicy` trigger override for `bundleID`, or `nil` to inherit
    /// group and snippet defaults. Never returns an override for DevType's own bundle ID.
    public func expansionPolicy(for bundleID: String?) -> ExpansionPolicy? {
        expansionPolicy(for: bundleID, windowTitle: nil, browserURL: nil)
    }

    /// Returns the effective `ExpansionPolicy` override for `(bundleID, windowTitle, browserURL)`,
    /// checking matching context rules in specificity order before falling back to the base
    /// `bundleID` rule. Never returns an override for DevType's own bundle ID.
    public func expansionPolicy(
        for bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> ExpansionPolicy? {
        if let bundleID, !bundleID.isEmpty, isSelfBundleIdentifier(bundleID) {
            return nil
        }
        let canonical = bundleID.flatMap(Self.normalizeBundleID)
        lock.lock()
        defer { lock.unlock() }
        for entry in compiledContextRules
            where entry.matches(bundleID: canonical, windowTitle: windowTitle, browserURL: browserURL) {
            if let policy = entry.contextRule.rule.expansionPolicy {
                return policy
            }
        }
        guard let canonical else { return nil }
        return lockedRule(forCanonical: canonical)?.expansionPolicy
    }

    /// Returns the per-app `AppInjectionPolicy` override for `bundleID`, if set.
    public func injectionPolicy(for bundleID: String) -> AppInjectionPolicy? {
        rule(for: bundleID)?.injectionPolicy
    }

    /// Returns the per-app `AppIntentProfile` override for `bundleID`, if set.
    public func aiIntentProfile(for bundleID: String?) -> AppIntentProfile? {
        guard let bundleID,
              !bundleID.isEmpty,
              !isSelfBundleIdentifier(bundleID),
              let canonical = Self.normalizeBundleID(bundleID) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return lockedRule(forCanonical: canonical)?.aiIntentProfile
    }

    /// Returns the per-app built-in AI action ranking override for `bundleID`, if set.
    public func aiActionOrderOverride(for bundleID: String?) -> [AITransformKind]? {
        guard let bundleID,
              !bundleID.isEmpty,
              !isSelfBundleIdentifier(bundleID),
              let canonical = Self.normalizeBundleID(bundleID) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return lockedRule(forCanonical: canonical)?.aiActionOrderOverride
    }

    /// Resolves the effective writing-style learning policy for `bundleID`.
    /// Blocked/muted apps always resolve to `.mute` (fail-closed).
    public func styleLearningPolicy(for bundleID: String?) -> AppStyleLearningPolicy {
        guard let bundleID,
              !bundleID.isEmpty,
              !isSelfBundleIdentifier(bundleID),
              let canonical = Self.normalizeBundleID(bundleID) else {
            return .inherit
        }
        if isBlocked(canonical) {
            return .mute
        }
        lock.lock()
        defer { lock.unlock() }
        return lockedRule(forCanonical: canonical)?.styleLearningPolicy ?? .inherit
    }

    /// Returns the per-app writing-style tone hint for `bundleID`, or `nil` when unset or muted.
    public func styleToneHint(for bundleID: String?) -> String? {
        guard let bundleID,
              !bundleID.isEmpty,
              !isSelfBundleIdentifier(bundleID),
              let canonical = Self.normalizeBundleID(bundleID),
              !isBlocked(canonical) else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        guard let rule = lockedRule(forCanonical: canonical),
              rule.styleLearningPolicy != .mute else {
            return nil
        }
        return rule.styleToneHint
    }

    /// Returns all per-app rules that carry a non-default writing-style policy or tone hint.
    public func allStylePreferences() -> [(bundleID: String, policy: AppStyleLearningPolicy, toneHint: String?)] {
        lock.lock()
        let snapshot = document.rules
        lock.unlock()
        return snapshot
            .compactMap { key, rule -> (bundleID: String, policy: AppStyleLearningPolicy, toneHint: String?)? in
                guard rule.hasStyleOverride else { return nil }
                return (bundleID: key, policy: rule.styleLearningPolicy ?? .inherit, toneHint: rule.styleToneHint)
            }
            .sorted { $0.bundleID.localizedCaseInsensitiveCompare($1.bundleID) == .orderedAscending }
    }

    /// Returns all per-app rules that define a delivery policy override.
    public func allInjectionPolicies() -> [(bundleID: String, policy: AppInjectionPolicy)] {
        lock.lock()
        let snapshot = document.rules
        lock.unlock()
        return snapshot
            .compactMap { key, rule in
                rule.injectionPolicy.map { (bundleID: key, policy: $0) }
            }
            .sorted { $0.bundleID.localizedCaseInsensitiveCompare($1.bundleID) == .orderedAscending }
    }

    /// Canonical bundle identifiers that default to `.localOnly` AI egress (password managers
    /// and terminal emulators) unless explicitly overridden by a user `AppRule`.
    public static let defaultLocalOnlyBundleIDs: Set<String> = [
        // Password managers & credential vaults
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.keepassxc.keepassxc",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "com.dashlane.dashlane",
        "com.lastpass.lastpass",
        "com.enpass.enpass",
        "com.nordpass.macos",
        // Terminal emulators
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "com.mitchellh.ghostty",
        "co.zeit.hyper"
    ]

    /// Sensitive banking and medical browser domain suffixes that default to `.localOnly` AI egress.
    public static let defaultLocalOnlyDomainSuffixes: [String] = [
        // Banking & financial institutions
        "chase.com",
        "bankofamerica.com",
        "wellsfargo.com",
        "citibank.com",
        "citi.com",
        "capitalone.com",
        "americanexpress.com",
        "fidelity.com",
        "schwab.com",
        "vanguard.com",
        "paypal.com",
        "stripe.com",
        "usbank.com",
        "pnc.com",
        "td.com",
        "hsbc.com",
        "barclays.co.uk",
        // Medical & patient portals
        "mychart.com",
        "myhealth.va.gov",
        "kp.org",
        "uhc.com",
        "aetna.com",
        "cigna.com",
        "anthem.com",
        "mayoclinic.org",
        "clevelandclinic.org",
        "humana.com"
    ]

    /// Built-in default AI egress policy for `bundleID` and optional browser `pageHost` when no
    /// explicit user override is set.
    public static func defaultAIEgressPolicy(
        for bundleID: String?,
        pageHost: String? = nil
    ) -> AIEgressPolicy {
        if let bundleID,
           let canonical = normalizeBundleID(bundleID),
           defaultLocalOnlyBundleIDs.contains(canonical.lowercased()) {
            return .localOnly
        }
        if let pageHost, isSensitiveDomain(pageHost) {
            return .localOnly
        }
        return .allowCloud
    }

    /// True when `host` matches a built-in sensitive banking or medical browser domain.
    public static func isSensitiveDomain(_ host: String) -> Bool {
        let normalized = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return false }
        for suffix in defaultLocalOnlyDomainSuffixes {
            if normalized == suffix || normalized.hasSuffix(".\(suffix)") {
                return true
            }
        }
        let labels = normalized.split(separator: ".")
        let sensitiveLabels: Set<Substring> = ["banking", "onlinebanking", "mychart", "patientportal"]
        return labels.contains { sensitiveLabels.contains($0) }
    }

    /// Returns the explicit per-app `AIEgressPolicy` override for `bundleID`, if set.
    public func aiEgressPolicy(for bundleID: String) -> AIEgressPolicy? {
        rule(for: bundleID)?.aiEgressPolicy
    }

    /// Resolves the effective AI egress policy for `bundleID`, optional browser `pageHost`,
    /// optional `windowTitle`, and optional `browserURL`.
    /// Explicit non-`.inherit` user rules take precedence over built-in `.localOnly` defaults.
    /// When a site or window rule could apply but the URL or title is unknown (`nil`), the result is
    /// the strictest policy that could be in force.
    public func resolvedAIEgressPolicy(
        for bundleID: String?,
        pageHost: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil
    ) -> AIEgressPolicy {
        let effectiveHost = pageHost ?? browserURL.flatMap(Self.extractHost(fromURLString:))
        if let bundleID, isSelfBundleIdentifier(bundleID) {
            return Self.defaultAIEgressPolicy(for: bundleID, pageHost: effectiveHost)
        }
        let canonical = bundleID.flatMap(Self.normalizeBundleID)
        lock.lock()
        var explicit: AIEgressPolicy?
        var possible: [AIEgressPolicy] = []
        for entry in compiledContextRules where explicit == nil {
            guard let policy = entry.contextRule.rule.aiEgressPolicy, policy != .inherit else { continue }
            switch entry.evaluate(
                bundleID: canonical,
                windowTitle: windowTitle,
                browserURL: browserURL,
                pageHost: pageHost
            ) {
            case .matches:
                explicit = policy
            case .unknown:
                possible.append(policy)
            case .doesNotMatch:
                break
            }
        }
        if explicit == nil, let canonical {
            let basePolicy = lockedRule(forCanonical: canonical)?.aiEgressPolicy
            if let basePolicy, basePolicy != .inherit {
                explicit = basePolicy
            }
        }
        lock.unlock()
        let known = explicit ?? Self.defaultAIEgressPolicy(for: bundleID, pageHost: effectiveHost)
        let candidates = possible + [known]
        if candidates.contains(.blockAI) { return .blockAI }
        if candidates.contains(.localOnly) { return .localOnly }
        return known
    }

    /// Resolves the effective injection policy for `bundleID` after merging per-app and global defaults.
    public func resolvedInjectionPolicy(for bundleID: String?) -> ResolvedInjectionPolicy {
        resolvedInjectionPolicy(for: bundleID, windowTitle: nil, browserURL: nil)
    }

    /// Resolves the effective injection policy for `(bundleID, windowTitle, browserURL)` after
    /// checking matching context rules in specificity order, then the base `bundleID` rule, then
    /// global defaults.
    public func resolvedInjectionPolicy(
        for bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> ResolvedInjectionPolicy {
        lock.lock()
        let global = document.globalInjectionPolicy
        var appPolicy: AppInjectionPolicy?
        if let bundleID, isSelfBundleIdentifier(bundleID) {
            appPolicy = nil
        } else {
            let canonical = bundleID.flatMap(Self.normalizeBundleID)
            for entry in compiledContextRules
                where entry.matches(bundleID: canonical, windowTitle: windowTitle, browserURL: browserURL) {
                if let policy = entry.contextRule.rule.injectionPolicy {
                    appPolicy = policy
                    break
                }
            }
            if appPolicy == nil, let canonical {
                appPolicy = lockedRule(forCanonical: canonical)?.injectionPolicy
            }
        }
        lock.unlock()
        return AppInjectionPolicyStore.resolve(global: global, appPolicy: appPolicy, bundleID: bundleID)
    }

    private static func extractHost(fromURLString raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let host = URL(string: trimmed)?.host, !host.isEmpty {
            return host
        }
        if let host = URL(string: "https://\(trimmed)")?.host, !host.isEmpty {
            return host
        }
        return nil
    }

    /// Legacy compatibility projection of disabled bundle IDs.
    public func mutedBundleIDs() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return document.rules
            .compactMap { key, rule in rule.enabled ? nil : key }
            .sorted()
    }

    /// Bounded diagnostic projection of disabled bundle IDs.
    func mutedIdentifierProjection(limit: Int) -> (identifiers: [String], observedCount: Int) {
        let resolvedLimit = max(0, limit)
        var retained: [String] = []
        retained.reserveCapacity(min(resolvedLimit, 64))
        var observedCount = 0

        lock.lock()
        for (identifier, rule) in document.rules where !rule.enabled {
            if observedCount < Int.max { observedCount += 1 }
            guard resolvedLimit > 0 else { continue }
            if retained.count < resolvedLimit {
                retained.append(identifier)
                continue
            }
            guard let greatestIndex = retained.indices.max(by: {
                retained[$0] < retained[$1]
            }), identifier < retained[greatestIndex] else { continue }
            retained[greatestIndex] = identifier
        }
        lock.unlock()

        retained.sort()
        return (retained, observedCount)
    }

    /// Legacy compatibility snapshot for `AppInjectionPolicyStore`.
    public func injectionPolicySnapshot() -> AppInjectionPolicySnapshot {
        lock.lock()
        let global = document.globalInjectionPolicy
        let appPolicies = document.rules.reduce(into: [String: AppInjectionPolicy]()) { result, pair in
            if let policy = pair.value.injectionPolicy {
                result[pair.key] = policy
            }
        }
        lock.unlock()
        return AppInjectionPolicySnapshot(
            version: AppInjectionPolicyStore.persistenceSchemaVersion,
            globalPolicy: global,
            appPolicies: appPolicies
        )
    }

    private func lockedRule(forCanonical canonical: String) -> AppRule? {
        if let exact = document.rules[canonical] {
            return exact
        }
        return document.rules.first {
            $0.key.caseInsensitiveCompare(canonical) == .orderedSame
        }?.value
    }

    // MARK: - Mutations

    /// Inserts or updates a context rule. Rejects empty rules (no `bundleID`, `urlPattern`, or
    /// `windowTitlePattern`), rules targeting DevType's own bundle ID, and rules with invalid
    /// `regex:` window-title syntax.
    @discardableResult
    public func upsertContextRule(_ contextRule: AppContextRule) -> Bool {
        let clean = contextRule.sanitized()
        guard !clean.isEmpty else { return false }
        if let bundleID = clean.bundleID, isSelfBundleIdentifier(bundleID) {
            return false
        }
        if let titlePattern = clean.windowTitlePattern,
           case .failure = Self.validateWindowTitlePattern(titlePattern) {
            return false
        }
        persistSynchronized { doc in
            if let existingIndex = doc.contextRules.firstIndex(where: { $0.id == clean.id }) {
                doc.contextRules[existingIndex] = clean
            } else {
                doc.contextRules.append(clean)
            }
        }
        return true
    }

    public func removeContextRule(id: UUID) {
        persistSynchronized { doc in
            doc.contextRules.removeAll { $0.id == id }
        }
    }

    /// Reorders a stored context rule from `fromIndex` to `toIndex`.
    public func moveContextRule(fromIndex: Int, toIndex: Int) {
        persistSynchronized { doc in
            guard doc.contextRules.indices.contains(fromIndex),
                  doc.contextRules.indices.contains(toIndex),
                  fromIndex != toIndex else {
                return
            }
            let item = doc.contextRules.remove(at: fromIndex)
            doc.contextRules.insert(item, at: toIndex)
        }
    }

    public func setFilterMode(_ mode: AppFilterMode) {
        persistSynchronized { doc in
            doc.filterMode = mode
        }
    }

    public func setGlobalInjectionPolicy(_ policy: AppInjectionPolicy) {
        let clean = policy.sanitized()
        persistSynchronized { doc in
            doc.globalInjectionPolicy = clean
        }
    }

    public func setRule(_ rule: AppRule, for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        let clean = rule.sanitized()
        persistSynchronized { doc in
            Self.removeCaseInsensitiveAliases(of: canonical, in: &doc.rules)
            doc.rules[canonical] = clean
        }
    }

    public func removeRule(for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID) else { return }
        persistSynchronized { doc in
            Self.removeAllMatching(canonical, in: &doc.rules)
        }
    }

    /// Updates enablement for `bundleID` while preserving any trigger or delivery overrides.
    /// In `.allExcept` mode, re-enabling a rule with no overrides removes the redundant entry.
    /// In `.onlyListed` mode, disabling a rule with no overrides removes the redundant entry.
    public func setEnabled(_ enabled: Bool, for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        persistSynchronized { doc in
            Self.updateRule(canonical, in: &doc) { $0.enabled = enabled }
        }
    }

    /// Toggles expansion enablement for `bundleID` and returns the new `isBlocked` state.
    @discardableResult
    public func toggleEnabled(for bundleID: String) -> Bool {
        let currentlyBlocked = isBlocked(bundleID)
        setEnabled(currentlyBlocked, for: bundleID)
        return isBlocked(bundleID)
    }

    public func setAIEgressPolicy(_ policy: AIEgressPolicy?, for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        let normalizedPolicy: AIEgressPolicy? = policy == .inherit ? nil : policy
        persistSynchronized { doc in
            Self.updateRule(canonical, in: &doc) { $0.aiEgressPolicy = normalizedPolicy }
        }
    }

    public func setInjectionPolicy(_ policy: AppInjectionPolicy, for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        let clean = policy.sanitized()
        persistSynchronized { doc in
            Self.updateRule(canonical, in: &doc) { $0.injectionPolicy = clean }
        }
    }

    public func setStylePreferences(
        learningPolicy: AppStyleLearningPolicy?,
        toneHint: String?,
        for bundleID: String
    ) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        persistSynchronized { doc in
            Self.updateRule(canonical, in: &doc) {
                $0.styleLearningPolicy = learningPolicy
                $0.styleToneHint = toneHint
            }
        }
    }

    public func removeInjectionPolicy(for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID) else { return }
        persistSynchronized { doc in
            guard var existing = Self.popMatching(canonical, in: &doc.rules) else { return }
            existing.injectionPolicy = nil
            let isRedundantDefault = doc.filterMode == .allExcept
                && existing.enabled
                && !existing.hasOverrides
            if !isRedundantDefault {
                doc.rules[canonical] = existing
            }
        }
    }

    /// Sets or clears the per-app `AppIntentProfile` override while preserving other rule fields.
    public func setAIIntentProfile(_ profile: AppIntentProfile?, for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        persistSynchronized { doc in
            Self.updateRule(canonical, in: &doc) { $0.aiIntentProfile = profile }
        }
    }

    /// Sets or clears the per-app built-in AI action ranking override while preserving other rule fields.
    public func setAIActionOrderOverride(_ order: [AITransformKind]?, for bundleID: String) {
        guard let canonical = Self.normalizeBundleID(bundleID),
              !isSelfBundleIdentifier(canonical) else {
            return
        }
        persistSynchronized { doc in
            Self.updateRule(canonical, in: &doc) { $0.aiActionOrderOverride = order }
        }
    }

    public func replaceMutedApps(_ bundleIDs: [String]) {
        let sanitizedIDs = Set(
            bundleIDs.compactMap { raw -> String? in
                guard let canonical = Self.normalizeBundleID(raw),
                      !isSelfBundleIdentifier(canonical) else {
                    return nil
                }
                return canonical
            }
        )
        persistSynchronized { doc in
            // Re-enable rules that are no longer muted; prune if redundant in .allExcept mode.
            for key in Array(doc.rules.keys) {
                guard var rule = doc.rules[key] else { continue }
                let stillMuted = sanitizedIDs.contains { $0.caseInsensitiveCompare(key) == .orderedSame }
                if !stillMuted, !rule.enabled {
                    rule.enabled = true
                    if doc.filterMode == .allExcept, !rule.hasOverrides {
                        doc.rules.removeValue(forKey: key)
                    } else {
                        doc.rules[key] = rule
                    }
                }
            }
            for canonical in sanitizedIDs.sorted() {
                var rule = Self.popMatching(canonical, in: &doc.rules) ?? AppRule()
                rule.enabled = false
                doc.rules[canonical] = rule
            }
        }
    }

    @discardableResult
    public func mergeMutedApps(_ bundleIDs: [String]) -> Int {
        let sanitizedIDs = bundleIDs.compactMap { raw -> String? in
            guard let canonical = Self.normalizeBundleID(raw),
                  !isSelfBundleIdentifier(canonical) else {
                return nil
            }
            return canonical
        }
        guard !sanitizedIDs.isEmpty else { return 0 }

        var addedCount = 0
        persistSynchronized { doc in
            for canonical in sanitizedIDs {
                let existing = Self.popMatching(canonical, in: &doc.rules)
                if existing?.enabled != false {
                    addedCount += 1
                }
                var rule = existing ?? AppRule()
                rule.enabled = false
                doc.rules[canonical] = rule
            }
        }
        return addedCount
    }

    public func replaceInjectionPolicies(_ snapshot: AppInjectionPolicySnapshot) {
        persistSynchronized { doc in
            doc.globalInjectionPolicy = snapshot.globalPolicy.sanitized()
            // Clear existing delivery overrides while preserving enablement and other overrides.
            for key in Array(doc.rules.keys) {
                guard var rule = doc.rules[key] else { continue }
                rule.injectionPolicy = nil
                if doc.filterMode == .allExcept, rule.enabled, !rule.hasOverrides {
                    doc.rules.removeValue(forKey: key)
                } else {
                    doc.rules[key] = rule
                }
            }
            for rawKey in snapshot.appPolicies.keys.sorted() {
                guard let rawPolicy = snapshot.appPolicies[rawKey],
                      let canonical = Self.normalizeBundleID(rawKey),
                      !isSelfBundleIdentifier(canonical) else {
                    continue
                }
                var rule = Self.popMatching(canonical, in: &doc.rules) ?? AppRule()
                rule.injectionPolicy = rawPolicy.sanitized()
                doc.rules[canonical] = rule
            }
        }
    }

    public func resetInjectionPolicies() {
        replaceInjectionPolicies(AppInjectionPolicySnapshot())
    }

    /// Replaces the entire app rules snapshot (used when importing a `.devtype` package backup).
    public func replaceAll(_ snapshot: AppRuleSnapshot) {
        let sanitized = sanitizeExcludingSelf(snapshot)
        persistSynchronized { doc in
            doc = sanitized
        }
    }

    public func reset() {
        persistSynchronized { doc in
            doc = AppRuleSnapshot()
        }
    }

    /// The one way to change part of a rule. It edits the stored rule instead of rebuilding it, so
    /// a field a caller does not mention, including one added later, always survives. A rule left
    /// with nothing to say in the current filter mode is dropped.
    private static func updateRule(
        _ canonical: String,
        in document: inout AppRuleSnapshot,
        _ change: (inout AppRule) -> Void
    ) {
        var rule = popMatching(canonical, in: &document.rules) ?? AppRule()
        change(&rule)
        rule = rule.sanitized()
        let defaultEnabled = document.filterMode == .allExcept
        if rule.enabled != defaultEnabled || rule.hasOverrides {
            document.rules[canonical] = rule
        }
    }

    private static func removeCaseInsensitiveAliases(of canonical: String, in rules: inout [String: AppRule]) {
        let staleKeys = rules.keys.filter {
            $0 != canonical && $0.caseInsensitiveCompare(canonical) == .orderedSame
        }
        for key in staleKeys {
            rules.removeValue(forKey: key)
        }
    }

    private static func removeAllMatching(_ canonical: String, in rules: inout [String: AppRule]) {
        let matchingKeys = rules.keys.filter {
            $0.caseInsensitiveCompare(canonical) == .orderedSame
        }
        for key in matchingKeys {
            rules.removeValue(forKey: key)
        }
    }

    private static func popMatching(_ canonical: String, in rules: inout [String: AppRule]) -> AppRule? {
        let matchingKeys = rules.keys.filter {
            $0.caseInsensitiveCompare(canonical) == .orderedSame
        }
        var found: AppRule?
        for key in matchingKeys {
            if let value = rules.removeValue(forKey: key), found == nil {
                found = value
            }
        }
        return found
    }

    // MARK: - Migration

    /// Builds a unified `AppRuleSnapshot` from legacy `muted-apps.json` and
    /// `injection-policies.json` payloads without losing or duplicating any rule.
    public static func migratedSnapshot(
        mutedApps: [String]?,
        injectionPolicies: AppInjectionPolicySnapshot?
    ) -> AppRuleSnapshot {
        var rules: [String: AppRule] = [:]
        if let injectionPolicies {
            for rawKey in injectionPolicies.appPolicies.keys.sorted() {
                guard let policy = injectionPolicies.appPolicies[rawKey],
                      let canonical = normalizeBundleID(rawKey) else {
                    continue
                }
                removeCaseInsensitiveAliases(of: canonical, in: &rules)
                rules[canonical] = AppRule(
                    enabled: true,
                    expansionPolicy: nil,
                    injectionPolicy: policy.sanitized()
                )
            }
        }
        if let mutedApps {
            for rawID in mutedApps {
                guard let canonical = normalizeBundleID(rawID) else { continue }
                let existing = popMatching(canonical, in: &rules)
                rules[canonical] = AppRule(
                    enabled: false,
                    expansionPolicy: existing?.expansionPolicy,
                    injectionPolicy: existing?.injectionPolicy
                )
            }
        }
        return AppRuleSnapshot(
            version: persistenceSchemaVersion,
            filterMode: .allExcept,
            globalInjectionPolicy: injectionPolicies?.globalPolicy.sanitized() ?? .default,
            rules: rules
        )
    }

    /// One-time idempotent migration when `app-rules.json` is absent.
    /// Reads legacy `muted-apps.json` and `injection-policies.json` from the target directory
    /// (and falls back to `localDirectory` when seeding a `.devtype` package), writes
    /// `app-rules.json`, and leaves legacy files intact on disk for rollback safety.
    private static func migrateLegacySidecarsIfPresent(
        targetFileURL: URL,
        fallbackLocalDirectory: URL?,
        selfBundleIdentifierProvider: () -> String?
    ) -> AppRuleSnapshot? {
        guard !FileManager.default.fileExists(atPath: targetFileURL.path) else {
            return nil
        }
        let targetDirectory = targetFileURL.deletingLastPathComponent()
        let directLegacy = readLegacySidecars(in: targetDirectory)
        let resolvedLegacy: (mutedApps: [String]?, injectionPolicies: AppInjectionPolicySnapshot?)
        if directLegacy.mutedApps != nil || directLegacy.injectionPolicies != nil {
            resolvedLegacy = directLegacy
        } else if let fallbackLocalDirectory,
                  LibraryPackage.isPackageURL(targetDirectory),
                  targetDirectory.standardizedFileURL != fallbackLocalDirectory.standardizedFileURL {
            // Check if localDirectory already has app-rules.json first.
            let localRulesURL = fallbackLocalDirectory.appendingPathComponent(LibraryPackage.appRulesFileName)
            if let localRules = loadSnapshotFromDisk(fileURL: localRulesURL) {
                let sanitized = sanitizeSnapshot(localRules, excludingSelf: selfBundleIdentifierProvider)
                saveToDisk(sanitized, fileURL: targetFileURL, override: nil)
                DevTypeLog.store.info("[Store] Seeded package app-rules.json from local app-rules.json")
                return sanitized
            }
            resolvedLegacy = readLegacySidecars(in: fallbackLocalDirectory)
        } else {
            return nil
        }

        guard resolvedLegacy.mutedApps != nil || resolvedLegacy.injectionPolicies != nil else {
            return nil
        }

        let migrated = sanitizeSnapshot(
            migratedSnapshot(
                mutedApps: resolvedLegacy.mutedApps,
                injectionPolicies: resolvedLegacy.injectionPolicies
            ),
            excludingSelf: selfBundleIdentifierProvider
        )
        saveToDisk(migrated, fileURL: targetFileURL, override: nil)
        DevTypeLog.store.info(
            "[Store] Migrated legacy muted-apps.json / injection-policies.json into app-rules.json (\(migrated.rules.count, privacy: .public) rules)"
        )
        return migrated
    }

    private static func readLegacySidecars(
        in directory: URL
    ) -> (mutedApps: [String]?, injectionPolicies: AppInjectionPolicySnapshot?) {
        let mutedURL = directory.appendingPathComponent(LibraryPackage.mutedAppsFileName)
        let mutedApps: [String]?
        if FileManager.default.fileExists(atPath: mutedURL.path),
           let data = try? LibraryPackage.coordinatedReadMember(
               at: mutedURL,
               maxBytes: LibraryPackage.maxSidecarBytes
           ),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            mutedApps = decoded.filter { !$0.isEmpty }
        } else {
            mutedApps = nil
        }

        let policiesURL = directory.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        let injectionPolicies: AppInjectionPolicySnapshot?
        if FileManager.default.fileExists(atPath: policiesURL.path),
           let data = try? LibraryPackage.coordinatedReadMember(
               at: policiesURL,
               maxBytes: LibraryPackage.maxSidecarBytes
           ),
           !data.isEmpty,
           let decoded = try? AppInjectionPolicyStore.decodeSnapshot(from: data) {
            injectionPolicies = decoded
        } else {
            injectionPolicies = nil
        }

        return (mutedApps, injectionPolicies)
    }

    // MARK: - Persistence

    private func sanitizeExcludingSelf(_ snapshot: AppRuleSnapshot) -> AppRuleSnapshot {
        Self.sanitizeSnapshot(snapshot, excludingSelf: selfBundleIdentifierProvider)
    }

    private static func sanitizeSnapshot(
        _ snapshot: AppRuleSnapshot,
        excludingSelf selfProvider: () -> String?
    ) -> AppRuleSnapshot {
        var canonicalRules: [String: AppRule] = [:]
        for rawKey in snapshot.rules.keys.sorted() {
            guard let rawRule = snapshot.rules[rawKey],
                  let canonical = normalizeBundleID(rawKey),
                  !isSelfBundleIdentifier(canonical, provider: selfProvider) else {
                continue
            }
            removeCaseInsensitiveAliases(of: canonical, in: &canonicalRules)
            canonicalRules[canonical] = rawRule.sanitized()
        }
        let sanitizedContextRules = snapshot.contextRules.compactMap { raw -> AppContextRule? in
            let clean = raw.sanitized()
            guard !clean.isEmpty else { return nil }
            if let bundleID = clean.bundleID, isSelfBundleIdentifier(bundleID, provider: selfProvider) {
                return nil
            }
            return clean
        }
        return AppRuleSnapshot(
            version: persistenceSchemaVersion,
            filterMode: snapshot.filterMode,
            globalInjectionPolicy: snapshot.globalInjectionPolicy.sanitized(),
            rules: canonicalRules,
            contextRules: sanitizedContextRules
        )
    }

    private func persistSynchronized(_ mutate: (inout AppRuleSnapshot) -> Void) {
        let written = DispatchSemaphore(value: 0)
        lock.lock()
        mutate(&document)
        let snapshot = document
        let currentListeners = listeners
        let override = persistOverride
        let url: URL
        if let pinned = explicitFileURL {
            url = pinned
        } else if let adopted = adoptedDirectory {
            url = adopted.appendingPathComponent(LibraryPackage.appRulesFileName)
        } else {
            url = defaultDirectory().appendingPathComponent(LibraryPackage.appRulesFileName)
        }
        persistenceQueue.async {
            Self.saveToDisk(snapshot, fileURL: url, override: override)
            written.signal()
        }
        lock.unlock()

        if written.wait(timeout: .now() + Self.persistTimeout) == .timedOut {
            DevTypeLog.app.error(
                "[AppRules] persist did not land within \(Self.persistTimeout, privacy: .public)s — the in-memory change stands, the file is behind"
            )
        }
        currentListeners.forEach { $0() }
    }

    public static func encodeSnapshot(_ snapshot: AppRuleSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(snapshot)
    }

    public static func decodeSnapshot(from data: Data) throws -> AppRuleSnapshot {
        let decoded = try JSONDecoder().decode(AppRuleSnapshot.self, from: data)
        guard decoded.version <= persistenceSchemaVersion else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        var canonicalRules: [String: AppRule] = [:]
        for rawKey in decoded.rules.keys.sorted() {
            guard let rawRule = decoded.rules[rawKey],
                  let canonical = normalizeBundleID(rawKey) else {
                continue
            }
            removeCaseInsensitiveAliases(of: canonical, in: &canonicalRules)
            canonicalRules[canonical] = rawRule.sanitized()
        }
        let sanitizedContextRules = decoded.contextRules.compactMap { raw -> AppContextRule? in
            let clean = raw.sanitized()
            return clean.isEmpty ? nil : clean
        }
        return AppRuleSnapshot(
            version: persistenceSchemaVersion,
            filterMode: decoded.filterMode,
            globalInjectionPolicy: decoded.globalInjectionPolicy.sanitized(),
            rules: canonicalRules,
            contextRules: sanitizedContextRules
        )
    }

    private static func loadSnapshotFromDisk(fileURL: URL) -> AppRuleSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        do {
            let data = try LibraryPackage.coordinatedReadMember(
                at: fileURL,
                maxBytes: LibraryPackage.maxSidecarBytes
            )
            guard !data.isEmpty else { return nil }
            return try decodeSnapshot(from: data)
        } catch {
            // Starting empty would let the next save erase the user's mutes and AI blocks, so the
            // original is moved aside first. If that fails, `permitWrite` refuses the save.
            PersistedFileLoader.quarantineUnreadableFile(store: "AppRuleStore", fileURL: fileURL, error: error)
            return nil
        }
    }

    private static func saveToDisk(
        _ document: AppRuleSnapshot,
        fileURL: URL,
        override: ((_ data: Data, _ fileURL: URL) -> Void)?
    ) {
        let data: Data
        do {
            data = try encodeSnapshot(document)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to encode app rules \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return
        }
        if let override {
            override(data, fileURL)
            return
        }
        guard PersistedFileLoader.permitWrite(store: "AppRuleStore", fileURL: fileURL) else { return }
        do {
            try LibraryPackage.coordinatedWriteMember(data, to: fileURL)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to save app rules \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
