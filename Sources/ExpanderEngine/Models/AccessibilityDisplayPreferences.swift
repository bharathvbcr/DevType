import Foundation

/// How long DevType's own messages stay on screen, relative to the built-in timing.
public enum MessageDurationPreference: String, CaseIterable, Sendable {
    case standard
    case longer
    case longest

    public var multiplier: Double {
        switch self {
        case .standard: return 1
        case .longer: return 2
        case .longest: return 4
        }
    }
}

/// Which on-screen messages DevType also speaks through VoiceOver.
///
/// There is deliberately no "off": a spoken error is the only notice a non-sighted user gets,
/// and VoiceOver itself can be muted.
public enum MessageSpeechPreference: String, CaseIterable, Sendable {
    case all
    case warningsAndErrors
}

/// Accessibility choices that apply to DevType's own windows and messages.
///
/// The display flags are one-way: they can ask for more contrast or less motion than macOS does,
/// never less, so a system-wide setting always holds. Reads are nonisolated because
/// `ThemeEngine` resolves its first snapshot off the main actor.
public enum AccessibilityDisplayPreferences {
    /// Replaceable so tests never write the real preferences domain.
    public nonisolated(unsafe) static var defaults: UserDefaults = .standard

    /// Posted after a change to text size or a display flag, on the thread that made it.
    public static let displayDidChangeNotification = Notification.Name(
        "com.devtype.accessibilityDisplayPreferencesDidChange"
    )

    public static let textScaleKey = "devtype.accessibility.textScale"
    public static let increaseContrastKey = "devtype.accessibility.increaseContrast"
    public static let reduceMotionKey = "devtype.accessibility.reduceMotion"
    public static let reduceTransparencyKey = "devtype.accessibility.reduceTransparency"
    public static let differentiateWithoutColorKey = "devtype.accessibility.differentiateWithoutColor"
    public static let messageDurationKey = "devtype.accessibility.messageDuration"
    public static let messageSpeechKey = "devtype.accessibility.messageSpeech"
    public static let speaksShortcutHintsKey = "devtype.accessibility.speaksShortcutHints"

    /// The only sizes DevType's fixed-size panels are laid out for.
    public static let allowedTextScales: [Double] = [1.0, 1.1, 1.25, 1.5]

    /// Text size for DevType's windows, or `nil` to follow macOS.
    public static var textScale: Double? {
        get { normalizedTextScale((defaults.object(forKey: textScaleKey) as? NSNumber)?.doubleValue) }
        set {
            if let scale = normalizedTextScale(newValue) {
                defaults.set(scale, forKey: textScaleKey)
            } else {
                defaults.removeObject(forKey: textScaleKey)
            }
            postDisplayDidChange()
        }
    }

    /// Snaps `raw` to an allowed size; anything else, including non-finite values, is `nil`.
    /// The small tolerance accepts `defaults write -float 1.1`, which stores a 32-bit value.
    public static func normalizedTextScale(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        return allowedTextScales.first { abs($0 - raw) < 0.001 }
    }

    public static var increaseContrast: Bool {
        get { defaults.bool(forKey: increaseContrastKey) }
        set { setDisplayFlag(newValue, forKey: increaseContrastKey) }
    }

    public static var reduceMotion: Bool {
        get { defaults.bool(forKey: reduceMotionKey) }
        set { setDisplayFlag(newValue, forKey: reduceMotionKey) }
    }

    public static var reduceTransparency: Bool {
        get { defaults.bool(forKey: reduceTransparencyKey) }
        set { setDisplayFlag(newValue, forKey: reduceTransparencyKey) }
    }

    public static var differentiateWithoutColor: Bool {
        get { defaults.bool(forKey: differentiateWithoutColorKey) }
        set { setDisplayFlag(newValue, forKey: differentiateWithoutColorKey) }
    }

    public static var messageDuration: MessageDurationPreference {
        get { defaults.string(forKey: messageDurationKey).flatMap(MessageDurationPreference.init) ?? .standard }
        set { defaults.set(newValue.rawValue, forKey: messageDurationKey) }
    }

    public static var messageSpeech: MessageSpeechPreference {
        get { defaults.string(forKey: messageSpeechKey).flatMap(MessageSpeechPreference.init) ?? .all }
        set { defaults.set(newValue.rawValue, forKey: messageSpeechKey) }
    }

    /// Whether spoken task messages end with the shortcut that cancels or finishes the task.
    public static var speaksShortcutHints: Bool {
        get { defaults.object(forKey: speaksShortcutHintsKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: speaksShortcutHintsKey) }
    }

    private static func setDisplayFlag(_ value: Bool, forKey key: String) {
        defaults.set(value, forKey: key)
        postDisplayDidChange()
    }

    private static func postDisplayDidChange() {
        NotificationCenter.default.post(name: displayDidChangeNotification, object: nil)
    }
}
