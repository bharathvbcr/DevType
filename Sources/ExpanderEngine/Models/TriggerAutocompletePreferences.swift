import Foundation

/// Keys that accept the highlighted candidate in the non-activating trigger autocomplete popup.
public enum TriggerAutocompleteAcceptKey: String, CaseIterable, Equatable, Sendable {
    case tab
    case returnKey
    case tabOrReturn

    public var acceptsTab: Bool {
        self == .tab || self == .tabOrReturn
    }

    public var acceptsReturn: Bool {
        self == .returnKey || self == .tabOrReturn
    }
}

/// Lock-cached user preferences for inline caret-anchored trigger autocomplete.
///
/// Tap-thread reads (`isEnabled`, `minPrefixLength`, `acceptKey`, `isNumberShortcutsEnabled`)
/// read exclusively from an `UnfairLock`-guarded cache so `TapRunLoopThread` never touches
/// `UserDefaults` on the keystroke path.
public enum TriggerAutocompletePreferences {
    public static let enabledDefaultsKey = "devtype.triggerAutocomplete.enabled"
    public static let minPrefixLengthDefaultsKey = "devtype.triggerAutocomplete.minPrefixLength"
    public static let acceptKeyDefaultsKey = "devtype.triggerAutocomplete.acceptKey"
    public static let numberShortcutsEnabledDefaultsKey = "devtype.triggerAutocomplete.numberShortcutsEnabled"

    public static let defaultEnabled = true
    public static let defaultMinPrefixLength = 2
    public static let minPrefixLengthFloor = 1
    public static let minPrefixLengthCeiling = 12
    /// Tab only: Return sends a chat message or runs a shell command, and a word that happens to
    /// start a trigger must not turn that into an insertion unless the user asks for it.
    public static let defaultAcceptKey: TriggerAutocompleteAcceptKey = .tab
    public static let defaultNumberShortcutsEnabled = true

    private struct Snapshot: Equatable, Sendable {
        var isEnabled: Bool
        var minPrefixLength: Int
        var acceptKey: TriggerAutocompleteAcceptKey
        var isNumberShortcutsEnabled: Bool
    }

    private static let lock = UnfairLock()
    private nonisolated(unsafe) static var cached = loadSnapshot(from: .standard)

    public static var isEnabled: Bool {
        get { lock.withLock { cached.isEnabled } }
        set { setEnabled(newValue, defaults: .standard) }
    }

    public static var minPrefixLength: Int {
        get { lock.withLock { cached.minPrefixLength } }
        set { setMinPrefixLength(newValue, defaults: .standard) }
    }

    public static var acceptKey: TriggerAutocompleteAcceptKey {
        get { lock.withLock { cached.acceptKey } }
        set { setAcceptKey(newValue, defaults: .standard) }
    }

    public static var isNumberShortcutsEnabled: Bool {
        get { lock.withLock { cached.isNumberShortcutsEnabled } }
        set { setNumberShortcutsEnabled(newValue, defaults: .standard) }
    }

    public static func clampedMinPrefixLength(_ value: Int) -> Int {
        guard value > 0 else { return defaultMinPrefixLength }
        return min(max(value, minPrefixLengthFloor), minPrefixLengthCeiling)
    }

    public static func storedEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: enabledDefaultsKey) == nil {
            return defaultEnabled
        }
        return defaults.bool(forKey: enabledDefaultsKey)
    }

    public static func storedMinPrefixLength(defaults: UserDefaults = .standard) -> Int {
        clampedMinPrefixLength(defaults.integer(forKey: minPrefixLengthDefaultsKey))
    }

    public static func storedAcceptKey(defaults: UserDefaults = .standard) -> TriggerAutocompleteAcceptKey {
        guard let raw = defaults.string(forKey: acceptKeyDefaultsKey),
              let parsed = TriggerAutocompleteAcceptKey(rawValue: raw) else {
            return defaultAcceptKey
        }
        return parsed
    }

    public static func storedNumberShortcutsEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: numberShortcutsEnabledDefaultsKey) == nil {
            return defaultNumberShortcutsEnabled
        }
        return defaults.bool(forKey: numberShortcutsEnabledDefaultsKey)
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledDefaultsKey)
        reload(defaults: defaults)
    }

    public static func setMinPrefixLength(_ length: Int, defaults: UserDefaults = .standard) {
        let clamped = clampedMinPrefixLength(length)
        defaults.set(clamped, forKey: minPrefixLengthDefaultsKey)
        reload(defaults: defaults)
    }

    public static func setAcceptKey(
        _ key: TriggerAutocompleteAcceptKey,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(key.rawValue, forKey: acceptKeyDefaultsKey)
        reload(defaults: defaults)
    }

    public static func setNumberShortcutsEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: numberShortcutsEnabledDefaultsKey)
        reload(defaults: defaults)
    }

    public static func reload(defaults: UserDefaults = .standard) {
        let next = loadSnapshot(from: defaults)
        lock.withLock {
            cached = next
        }
    }

    private static func loadSnapshot(from defaults: UserDefaults) -> Snapshot {
        Snapshot(
            isEnabled: storedEnabled(defaults: defaults),
            minPrefixLength: storedMinPrefixLength(defaults: defaults),
            acceptKey: storedAcceptKey(defaults: defaults),
            isNumberShortcutsEnabled: storedNumberShortcutsEnabled(defaults: defaults)
        )
    }
}
