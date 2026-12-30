import Foundation

/// Which backend `AITransformRouter` selects for AI text transforms.
public enum AIProviderMode: String, Sendable, Equatable, CaseIterable {
    /// Use Apple Foundation Models when available on macOS 26+, otherwise fall back to an
    /// installed embedded local model or the configured loopback local LLM server.
    case automatic
    /// Always use Apple Foundation Models (macOS 26+).
    case appleIntelligence
    /// Always use the embedded in-process local LLM runtime (macOS 14+).
    case embeddedLocalLLM
    /// Always use the configured loopback local LLM server (Ollama or OpenAI-compatible).
    case localLLM
    /// Always use the configured direct-to-provider cloud AI backend (opt-in BYOK).
    case cloudProvider

    public var localizationKey: String {
        switch self {
        case .automatic: return "prefs.ai.provider.automatic"
        case .appleIntelligence: return "prefs.ai.provider.appleIntelligence"
        case .embeddedLocalLLM: return "prefs.ai.backend.embedded"
        case .localLLM: return "prefs.ai.provider.localLLM"
        case .cloudProvider: return "prefs.ai.provider.cloudProvider"
        }
    }

    /// Intrinsic data locality for this provider mode when no cloud backend is configured.
    public var defaultDataLocality: AIDataLocality {
        switch self {
        case .automatic, .appleIntelligence, .embeddedLocalLLM, .localLLM:
            return .onDevice
        case .cloudProvider:
            return .cloud
        }
    }
}

/// Which surface shows an AI preview.
public enum AIPreviewStyle: String, Sendable, Equatable, CaseIterable {
    /// A small bar at the insertion point for short selections, the full panel for the rest.
    case automatic
    /// Always the full panel, which takes keyboard focus.
    case alwaysFullPanel

    public var localizationKey: String {
        switch self {
        case .automatic: return "prefs.ai.previewStyle.automatic"
        case .alwaysFullPanel: return "prefs.ai.previewStyle.alwaysFullPanel"
        }
    }
}

/// Supported direct-to-provider cloud AI APIs for opt-in BYOK text transforms.
public enum CloudAIProvider: String, Sendable, Equatable, CaseIterable {
    case openai
    case anthropic
    case gemini
    case openrouter

    public var localizationKey: String {
        switch self {
        case .openai: return "prefs.ai.cloud.provider.openai"
        case .anthropic: return "prefs.ai.cloud.provider.anthropic"
        case .gemini: return "prefs.ai.cloud.provider.gemini"
        case .openrouter: return "prefs.ai.cloud.provider.openrouter"
        }
    }

    /// Fixed HTTPS host allowlisted for this provider.
    public var allowedHost: String {
        switch self {
        case .openai: return "api.openai.com"
        case .anthropic: return "api.anthropic.com"
        case .gemini: return "generativelanguage.googleapis.com"
        case .openrouter: return "openrouter.ai"
        }
    }

    public var allowedHosts: Set<String> {
        [allowedHost]
    }

    /// Where the user creates an API key for this provider. Opened in the browser only when they
    /// ask; requests never go here.
    public var apiKeyPageURL: URL? {
        switch self {
        case .openai: return URL(string: "https://platform.openai.com/api-keys")
        case .anthropic: return URL(string: "https://console.anthropic.com/settings/keys")
        case .gemini: return URL(string: "https://aistudio.google.com/app/apikey")
        case .openrouter: return URL(string: "https://openrouter.ai/keys")
        }
    }

    /// Recommended default model identifier for each provider.
    public var defaultModel: String {
        switch self {
        case .openai: return "gpt-4o-mini"
        case .anthropic: return "claude-3-5-haiku-latest"
        case .gemini: return "gemini-2.5-flash"
        case .openrouter: return "openai/gpt-4o-mini"
        }
    }

    /// Dedicated macOS Keychain service name for this provider's API key.
    public var keychainServiceName: String {
        "com.devtype.cloud-ai.\(rawValue)-api-key"
    }

    public var keychainAccountName: String {
        "CloudAIAPIKey"
    }
}

/// Persistence for the Preferences AI tab and runtime gates (`devtype.ai.*`).
///
/// Master enable defaults **on** when unset so explicit on-demand AI and local transforms
/// work immediately on fresh installs. Passive background `SelectionMonitor` caching for
/// typed AI triggers is gated separately by `isTypedTriggersEnabled`, which defaults **off**.
/// Per-action output mode falls back to `AITransformKind.defaultOutputMode` when unset.
/// Typed-path allowlist: empty means all apps; non-empty restricts to listed bundle IDs.
public enum AIPreferences {
    public static let enabledKey = SelectionMonitor.aiEnabledDefaultsKey
    public static let typedTriggersEnabledKey = SelectionMonitor.typedTriggersEnabledDefaultsKey
    public static let typedPathAllowlistKey = "devtype.ai.typedPathAllowlist"

    private static func outputModeKey(for kind: AITransformKind) -> String {
        "devtype.ai.outputMode.\(kind.rawValue)"
    }

    // MARK: - Master enable

    /// Whether explicit on-device AI and local transforms are enabled.
    ///
    /// Defaults **on** when unset so fresh installs can use Home sandbox, hotkey, and palette
    /// actions without first visiting Preferences.
    public static var isEnabled: Bool {
        get {
            guard UserDefaults.standard.object(forKey: enabledKey) != nil else {
                return true
            }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            SelectionMonitor.shared.syncWithPreferences()
        }
    }

    /// Whether passive background `SelectionMonitor` caching is enabled for typed AI triggers.
    ///
    /// Defaults **off** so fresh installs do not watch selections in other apps until opted in.
    public static var isTypedTriggersEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: typedTriggersEnabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: typedTriggersEnabledKey)
            SelectionMonitor.shared.syncWithPreferences()
        }
    }

    /// One-time upgrade step for the split between the master switch and passive selection
    /// caching. Before the split, an explicit `enabledKey == true` also ran `SelectionMonitor`
    /// for typed AI triggers; afterwards that needs `typedTriggersEnabledKey`, which an
    /// upgraded install does not have, so typed triggers would silently lose their cached
    /// selection. Carries the old behaviour forward when the user had explicitly turned AI on.
    ///
    /// Always writes the key when it is absent, so it runs once: a fresh install records
    /// `false` and a later explicit AI toggle can never opt it into background monitoring.
    ///
    /// - Returns: `true` when this call wrote the key.
    @discardableResult
    public static func migrateTypedTriggersOptInIfNeeded(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: typedTriggersEnabledKey) == nil else { return false }
        let explicitlyEnabled = defaults.object(forKey: enabledKey) != nil
            && defaults.bool(forKey: enabledKey)
        defaults.set(explicitlyEnabled, forKey: typedTriggersEnabledKey)
        return true
    }

    // MARK: - Output mode

    public static func outputMode(for kind: AITransformKind) -> AIOutputMode {
        let key = outputModeKey(for: kind)
        guard let raw = UserDefaults.standard.string(forKey: key),
              let mode = AIOutputMode(rawValue: raw) else {
            return kind.defaultOutputMode
        }
        return mode
    }

    public static func setOutputMode(_ mode: AIOutputMode, for kind: AITransformKind) {
        UserDefaults.standard.set(mode.rawValue, forKey: outputModeKey(for: kind))
    }

    public static func resetOutputMode(for kind: AITransformKind) {
        UserDefaults.standard.removeObject(forKey: outputModeKey(for: kind))
    }

    // MARK: - Preview style

    public static let previewStyleKey = "devtype.ai.previewStyle"

    /// Where a preview opens. Applies only to actions whose output mode is `.preview`.
    public static var previewStyle: AIPreviewStyle {
        get { previewStyle(defaults: .standard) }
        set { setPreviewStyle(newValue, defaults: .standard) }
    }

    public static func previewStyle(defaults: UserDefaults) -> AIPreviewStyle {
        defaults.string(forKey: previewStyleKey).flatMap(AIPreviewStyle.init(rawValue:)) ?? .automatic
    }

    public static func setPreviewStyle(_ style: AIPreviewStyle, defaults: UserDefaults) {
        defaults.set(style.rawValue, forKey: previewStyleKey)
    }

    // MARK: - Markdown removal

    public static let removesMarkdownKey = "devtype.ai.removeMarkdown"

    /// Whether Markdown a model volunteers is taken off before the text is written.
    ///
    /// Defaults **on**, which is why this cannot use `UserDefaults.bool` — that reads an
    /// unset key as `false`, and the default that matters here is the one a user who has
    /// never opened Preferences gets. DevType writes into fields that render no Markdown;
    /// leaving it in is the surprising behaviour, not removing it.
    public static var removesMarkdown: Bool {
        get {
            guard UserDefaults.standard.object(forKey: removesMarkdownKey) != nil else {
                return true
            }
            return UserDefaults.standard.bool(forKey: removesMarkdownKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: removesMarkdownKey) }
    }

    /// Policy for the voice correction stage. Dictation is spoken, so there is no author
    /// layout to owe — anything Markdown-shaped in the result was added by the model.
    public static var voiceMarkdownPolicy: AIMarkdownPolicy {
        removesMarkdown ? .strip : .preserve
    }

    // MARK: - Typed-path allowlist

    /// Bundle IDs allowed to use the typed AI path. Empty = every app, except that a stored value
    /// that cannot be decoded reads as empty here and is denied for every app by
    /// `isTypedPathAllowed` (see `typedPathAllowlistIsUnreadable`).
    public static var typedPathAllowlist: [String] {
        get {
            if case .value(let decoded) = PersistedFileLoader.readDefaultsValue(
                [String].self, store: "AI typed-path allowlist", key: typedPathAllowlistKey
            ) { return decoded.filter { !$0.isEmpty }.sorted() }
            return []
        }
        set {
            let cleaned = Array(Set(newValue.filter { !$0.isEmpty })).sorted()
            guard let data = try? JSONEncoder().encode(cleaned) else { return }
            UserDefaults.standard.set(data, forKey: typedPathAllowlistKey)
        }
    }

    /// True when a stored allowlist exists but cannot be read. An empty list means "every app", so
    /// decoding a corrupt value to `[]` would silently widen access; the raw value is preserved and
    /// the typed path is denied everywhere until the user saves a list again.
    public static var typedPathAllowlistIsUnreadable: Bool {
        if case .undecodable = PersistedFileLoader.readDefaultsValue(
            [String].self, store: "AI typed-path allowlist", key: typedPathAllowlistKey
        ) { return true }
        return false
    }

    public static func isTypedPathAllowed(bundleID: String) -> Bool {
        let list: [String]
        switch PersistedFileLoader.readDefaultsValue(
            [String].self, store: "AI typed-path allowlist", key: typedPathAllowlistKey
        ) {
        case .undecodable: return false
        case .unset: list = []
        case .value(let decoded): list = decoded.filter { !$0.isEmpty }.sorted()
        }
        if list.isEmpty { return true }
        guard !bundleID.isEmpty else { return false }
        return list.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    /// Test seam: supplies DevType's own bundle identifier for self-exclusion checks.
    static var selfBundleIdentifierProvider: () -> String? = { Bundle.main.bundleIdentifier }

    public static func isSelfBundleIdentifier(_ bundleID: String) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let selfID = selfBundleIdentifierProvider()?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !selfID.isEmpty else {
            return false
        }
        return trimmed.caseInsensitiveCompare(selfID) == .orderedSame
    }

    public static func addTypedPathApp(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSelfBundleIdentifier(trimmed) else { return }
        var list = typedPathAllowlist
        if list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { return }
        list.append(trimmed)
        typedPathAllowlist = list
    }

    public static func removeTypedPathApps(_ bundleIDs: [String]) {
        let remove = Set(bundleIDs.map { $0.lowercased() })
        typedPathAllowlist = typedPathAllowlist.filter { !remove.contains($0.lowercased()) }
    }

    // MARK: - Provider & local LLM model

    public static let providerModeKey = "devtype.ai.providerMode"
    public static let localModelOverrideKey = "devtype.ai.localModelOverride"

    /// Active AI backend selection. Defaults to `.appleIntelligence`.
    ///
    /// The local LLM path (`.localLLM`, and `.automatic`'s fallback to it) sends the selected
    /// text to whatever server answers on the configured loopback port, so it is opt-in: a user
    /// who never chose a provider keeps the Apple-only behaviour DevType had before local LLM
    /// support, and never has text sent to a local server they did not pick.
    public static let defaultProviderMode: AIProviderMode = .appleIntelligence

    public static var providerMode: AIProviderMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: providerModeKey),
                  let mode = AIProviderMode(rawValue: raw) else {
                return defaultProviderMode
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: providerModeKey)
        }
    }

    /// Optional model name override for AI transforms on the local LLM backend.
    /// When `nil`, falls back to `VoicePreferences.localLLMModel`.
    public static var localModelOverride: String? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: localModelOverrideKey) else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: localModelOverrideKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: localModelOverrideKey)
            }
        }
    }

    /// Model identifier sent to the local loopback LLM server for AI transforms.
    public static var effectiveLocalModel: String {
        localModelOverride ?? VoicePreferences.localLLMModel
    }

    // MARK: - Cloud AI Provider (opt-in BYOK)

    public static let cloudProviderKey = "devtype.ai.cloudProvider"
    public static let cloudModelKey = "devtype.ai.cloudModel"
    public static let hasCloudTextConsentKey = "devtype.ai.hasCloudTextConsent"

    public static let defaultCloudProvider: CloudAIProvider = .openai

    /// Selected cloud AI provider when `providerMode == .cloudProvider`.
    public static var cloudProvider: CloudAIProvider {
        get {
            guard let raw = UserDefaults.standard.string(forKey: cloudProviderKey),
                  let provider = CloudAIProvider(rawValue: raw) else {
                return defaultCloudProvider
            }
            return provider
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: cloudProviderKey)
        }
    }

    /// Optional custom model identifier override for cloud AI transforms.
    /// When `nil`, falls back to `cloudProvider.defaultModel`.
    public static var cloudModel: String? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: cloudModelKey) else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: cloudModelKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: cloudModelKey)
            }
        }
    }

    /// Resolved model identifier sent to the active cloud provider.
    public static func effectiveCloudModel(for provider: CloudAIProvider = cloudProvider) -> String {
        cloudModel ?? provider.defaultModel
    }

    /// Explicit opt-in consent required before any text is uploaded to a remote cloud AI provider.
    ///
    /// Decoupled from provider selection and Keychain key storage so revoking this toggle stops
    /// all remote uploads immediately without deleting the user's saved API key. Defaults **off**.
    public static var hasCloudTextConsent: Bool {
        get { UserDefaults.standard.bool(forKey: hasCloudTextConsentKey) }
        set { UserDefaults.standard.set(newValue, forKey: hasCloudTextConsentKey) }
    }

    // MARK: - Semantic routing (C4 Stage 2)

    public static let semanticRoutingEnabledKey = "devtype.ai.semanticRoutingEnabled"

    /// When true, palette queries may use on-device Tool routing after a debounce.
    /// Off by default — Stage 1 NLEmbedding is the default soft-rank path.
    public static var isSemanticRoutingEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: semanticRoutingEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: semanticRoutingEnabledKey) }
    }

    // MARK: - Embedded Local LLM Runtime

    public static let selectedLocalModelIDKey = "devtype.ai.selectedLocalModelID"
    public static let embeddedIdleUnloadSecondsKey = "devtype.ai.embeddedIdleUnloadSeconds"

    /// Default idle timeout before the embedded runtime unloads model weights (5 minutes).
    public static let defaultEmbeddedIdleUnloadSeconds: TimeInterval = 300

    /// Identifier of the curated GGUF model selected for `EmbeddedLocalLLMBackend`.
    public static var selectedLocalModelID: String? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: selectedLocalModelIDKey) else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            if let newValue {
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    UserDefaults.standard.removeObject(forKey: selectedLocalModelIDKey)
                } else {
                    UserDefaults.standard.set(trimmed, forKey: selectedLocalModelIDKey)
                }
            } else {
                UserDefaults.standard.removeObject(forKey: selectedLocalModelIDKey)
            }
        }
    }

    /// Idle interval in seconds before `EmbeddedLocalLLMBackend` automatically releases
    /// resident model weights. `0` disables automatic idle unloading (memory pressure
    /// unloading always remains active).
    public static var embeddedIdleUnloadSeconds: TimeInterval {
        get {
            guard UserDefaults.standard.object(forKey: embeddedIdleUnloadSecondsKey) != nil else {
                return defaultEmbeddedIdleUnloadSeconds
            }
            let value = UserDefaults.standard.double(forKey: embeddedIdleUnloadSecondsKey)
            guard value.isFinite, value >= 0 else {
                return defaultEmbeddedIdleUnloadSeconds
            }
            return value
        }
        set {
            let clamped = newValue.isFinite && newValue >= 0 ? newValue : defaultEmbeddedIdleUnloadSeconds
            UserDefaults.standard.set(clamped, forKey: embeddedIdleUnloadSecondsKey)
        }
    }

    // MARK: - Proactive completion

    public static let proactiveCompletionEnabledKey = "devtype.ai.proactiveCompletion.enabled"
    public static let proactiveCompletionDebounceMsKey = "devtype.ai.proactiveCompletion.debounceMs"
    public static let proactiveCompletionAllowlistKey = "devtype.ai.proactiveCompletion.allowlist"
    public static let proactiveCompletionBlocklistKey = "devtype.ai.proactiveCompletion.blocklist"

    /// Default pause debounce before triggering a proactive completion (400 ms).
    public static let defaultProactiveCompletionDebounceMs = 400
    /// Valid range for the pause debounce delay in milliseconds.
    public static let proactiveCompletionDebounceMsRange = 150...2_000

    /// Opt-in toggle for pause-debounced proactive inline completion.
    /// Defaults **off** (`false`) so fresh installs never run background completion until opted in.
    public static var isProactiveCompletionEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: proactiveCompletionEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: proactiveCompletionEnabledKey) }
    }

    /// Pause debounce delay in milliseconds before proactive completion runs.
    /// Defaults to `defaultProactiveCompletionDebounceMs` (400 ms), clamped to `150...2000`.
    public static var proactiveCompletionDebounceMs: Int {
        get {
            guard UserDefaults.standard.object(forKey: proactiveCompletionDebounceMsKey) != nil else {
                return defaultProactiveCompletionDebounceMs
            }
            let raw = UserDefaults.standard.integer(forKey: proactiveCompletionDebounceMsKey)
            return min(
                proactiveCompletionDebounceMsRange.upperBound,
                max(proactiveCompletionDebounceMsRange.lowerBound, raw)
            )
        }
        set {
            let clamped = min(
                proactiveCompletionDebounceMsRange.upperBound,
                max(proactiveCompletionDebounceMsRange.lowerBound, newValue)
            )
            UserDefaults.standard.set(clamped, forKey: proactiveCompletionDebounceMsKey)
        }
    }

    /// Pause debounce interval in seconds derived from `proactiveCompletionDebounceMs`.
    public static var proactiveCompletionDebounceInterval: TimeInterval {
        Double(proactiveCompletionDebounceMs) / 1_000.0
    }

    /// Bundle IDs allowed to use proactive completion. Empty = all non-blocked apps, except that
    /// an undecodable stored value fails closed in `isProactiveCompletionAllowed(bundleID:)`.
    public static var proactiveCompletionAllowlist: [String] {
        get {
            if case .value(let decoded) = PersistedFileLoader.readDefaultsValue(
                [String].self,
                store: "AI proactive completion allowlist",
                key: proactiveCompletionAllowlistKey
            ) {
                return decoded.filter { !$0.isEmpty }.sorted()
            }
            return []
        }
        set {
            let cleaned = Array(Set(newValue.filter { !$0.isEmpty })).sorted()
            guard let data = try? JSONEncoder().encode(cleaned) else { return }
            UserDefaults.standard.set(data, forKey: proactiveCompletionAllowlistKey)
        }
    }

    /// True when a stored proactive completion allowlist exists but cannot be decoded.
    public static var proactiveCompletionAllowlistIsUnreadable: Bool {
        if case .undecodable = PersistedFileLoader.readDefaultsValue(
            [String].self,
            store: "AI proactive completion allowlist",
            key: proactiveCompletionAllowlistKey
        ) {
            return true
        }
        return false
    }

    /// Bundle IDs explicitly excluded from proactive completion.
    public static var proactiveCompletionBlocklist: [String] {
        get {
            if case .value(let decoded) = PersistedFileLoader.readDefaultsValue(
                [String].self,
                store: "AI proactive completion blocklist",
                key: proactiveCompletionBlocklistKey
            ) {
                return decoded.filter { !$0.isEmpty }.sorted()
            }
            return []
        }
        set {
            let cleaned = Array(Set(newValue.filter { !$0.isEmpty })).sorted()
            guard let data = try? JSONEncoder().encode(cleaned) else { return }
            UserDefaults.standard.set(data, forKey: proactiveCompletionBlocklistKey)
        }
    }

    /// True when a stored proactive completion blocklist exists but cannot be decoded.
    public static var proactiveCompletionBlocklistIsUnreadable: Bool {
        if case .undecodable = PersistedFileLoader.readDefaultsValue(
            [String].self,
            store: "AI proactive completion blocklist",
            key: proactiveCompletionBlocklistKey
        ) {
            return true
        }
        return false
    }

    /// Evaluates per-app allowlist/blocklist access for proactive completion.
    /// Fails closed whenever either stored list is undecodable or the bundle ID is DevType itself.
    public static func isProactiveCompletionAllowed(bundleID: String) -> Bool {
        guard !isSelfBundleIdentifier(bundleID) else { return false }

        let blocklist: [String]
        switch PersistedFileLoader.readDefaultsValue(
            [String].self,
            store: "AI proactive completion blocklist",
            key: proactiveCompletionBlocklistKey
        ) {
        case .undecodable:
            return false
        case .unset:
            blocklist = []
        case .value(let decoded):
            blocklist = decoded.filter { !$0.isEmpty }
        }

        if !bundleID.isEmpty,
           blocklist.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
            return false
        }

        let allowlist: [String]
        switch PersistedFileLoader.readDefaultsValue(
            [String].self,
            store: "AI proactive completion allowlist",
            key: proactiveCompletionAllowlistKey
        ) {
        case .undecodable:
            return false
        case .unset:
            allowlist = []
        case .value(let decoded):
            allowlist = decoded.filter { !$0.isEmpty }
        }

        if allowlist.isEmpty { return true }
        guard !bundleID.isEmpty else { return false }
        return allowlist.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    public static func addProactiveCompletionAllowlistApp(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSelfBundleIdentifier(trimmed) else { return }
        var list = proactiveCompletionAllowlist
        if list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { return }
        list.append(trimmed)
        proactiveCompletionAllowlist = list
    }

    public static func removeProactiveCompletionAllowlistApps(_ bundleIDs: [String]) {
        let remove = Set(bundleIDs.map { $0.lowercased() })
        proactiveCompletionAllowlist = proactiveCompletionAllowlist.filter {
            !remove.contains($0.lowercased())
        }
    }

    public static func addProactiveCompletionBlocklistApp(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = proactiveCompletionBlocklist
        if list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { return }
        list.append(trimmed)
        proactiveCompletionBlocklist = list
    }

    public static func removeProactiveCompletionBlocklistApps(_ bundleIDs: [String]) {
        let remove = Set(bundleIDs.map { $0.lowercased() })
        proactiveCompletionBlocklist = proactiveCompletionBlocklist.filter {
            !remove.contains($0.lowercased())
        }
    }
}

// MARK: - Localization keys for AI errors / availability

public extension AIModelAvailability {
    /// Key under LocalizationManager (`ai.availability.*`).
    var localizationKey: String {
        switch self {
        case .available:
            return "ai.availability.available"
        case .unavailable(let reason):
            return reason.localizationKey
        }
    }
}

public extension AIModelAvailability.Reason {
    var localizationKey: String {
        switch self {
        case .unsupportedOS: return "ai.availability.unsupportedOS"
        case .buildLacksFoundationModels: return "ai.availability.buildLacksFoundationModels"
        case .deviceNotEligible: return "ai.availability.deviceNotEligible"
        case .appleIntelligenceNotEnabled: return "ai.availability.notEnabled"
        case .modelNotReady: return "ai.availability.modelNotReady"
        case .localServerUnreachable: return "ai.availability.localServerUnreachable"
        case .localServerStillChecking: return "ai.availability.localServerStillChecking"
        case .localEndpointInvalid: return "ai.availability.localEndpointInvalid"
        case .cloudConsentRequired: return "ai.availability.cloudConsentRequired"
        case .cloudAPIKeyMissing: return "ai.availability.cloudAPIKeyMissing"
        case .cloudKeychainUnavailable: return "ai.availability.cloudKeychainUnavailable"
        }
    }
}

public extension AITransformError {
    /// Key under LocalizationManager (`ai.error.*` / refuse keys).
    var localizationKey: String {
        switch self {
        case .unavailable(let reason):
            return reason.localizationKey
        case .busy, .concurrentRequests:
            return "ai.error.busy"
        case .emptyInput:
            return "ai.error.emptyInput"
        case .missingInstructions:
            return "ai.error.missingInstructions"
        case .inputTooLarge:
            return "ai.error.inputTooLarge"
        case .guardrailViolation:
            return "ai.error.guardrail"
        case .exceededContextWindowSize:
            return "ai.error.contextWindow"
        case .rateLimited:
            return "ai.error.rateLimited"
        case .unsupportedLanguageOrLocale:
            return "ai.error.language"
        case .assetsUnavailable:
            return "ai.error.assets"
        case .decodingFailure:
            return "ai.error.decoding"
        case .responseTruncated:
            return "ai.error.responseTruncated"
        case .refusal:
            return "ai.error.refusal"
        case .unsupportedGuide:
            return "ai.error.unsupportedGuide"
        case .languageDrift:
            return "ai.error.languageDrift"
        case .unexpectedRewrite:
            return "ai.error.unexpectedRewrite"
        case .promptEcho:
            return "ai.error.promptEcho"
        case .discarded:
            return "ai.error.discarded"
        case .deferredBySystem:
            return "ai.error.deferredBySystem"
        case .localServerUnreachable:
            return "ai.error.localServerUnreachable"
        case .localEndpointInvalid:
            return "ai.error.localEndpointInvalid"
        case .localResponseTooLarge:
            return "ai.error.localResponseTooLarge"
        case .cloudConsentRequired:
            return "ai.error.cloudConsentRequired"
        case .cloudAPIKeyMissing:
            return "ai.error.cloudAPIKeyMissing"
        case .cloudKeychainUnavailable:
            return "ai.error.cloudKeychainUnavailable"
        case .cloudAuthenticationFailed:
            return "ai.error.cloudAuthenticationFailed"
        case .cloudQuotaExhausted:
            return "ai.error.cloudQuotaExhausted"
        case .cloudRequestTimedOut:
            return "ai.error.cloudRequestTimedOut"
        case .cloudProviderUnreachable:
            return "ai.error.cloudProviderUnreachable"
        case .cloudResponseTooLarge:
            return "ai.error.cloudResponseTooLarge"
        case .egressBlocked(let reason):
            return reason.localizationKey
        case .unknown:
            return "ai.error.unknown"
        }
    }
}

public extension AIEgressBlockReason {
    var localizationKey: String {
        switch self {
        case .recentTouchIDSecret: return "ai.error.egressBlocked.recentTouchIDSecret"
        case .privateKey: return "ai.error.egressBlocked.privateKey"
        case .highEntropyCredential: return "ai.error.egressBlocked.highEntropyCredential"
        case .appPolicyLocalOnly: return "ai.error.egressBlocked.appPolicyLocalOnly"
        case .appPolicyBlocked: return "ai.error.egressBlocked.appPolicyBlocked"
        }
    }
}
