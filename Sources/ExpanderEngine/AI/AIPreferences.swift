import Foundation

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

    // MARK: - Semantic routing (C4 Stage 2)

    public static let semanticRoutingEnabledKey = "devtype.ai.semanticRoutingEnabled"

    /// When true, palette queries may use on-device Tool routing after a debounce.
    /// Off by default — Stage 1 NLEmbedding is the default soft-rank path.
    public static var isSemanticRoutingEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: semanticRoutingEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: semanticRoutingEnabledKey) }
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
        case .unknown:
            return "ai.error.unknown"
        }
    }
}
