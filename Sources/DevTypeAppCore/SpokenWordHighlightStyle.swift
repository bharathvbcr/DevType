import AppKit

/// Shared spoken-word highlight attribute builder used by both `SpokenWordRangeHighlighter`
/// (inline read-only previews) and `VoiceOverlayAccessibilityCoordinator` (`VoiceHUDPanel`).
///
/// Ensures Differentiate Without Color always adds a single underline cue alongside color,
/// and Increase Contrast elevates highlight background alpha when a background fill is used.
enum SpokenWordHighlightStyle {
    static let standardBackgroundAlpha: CGFloat = 0.24
    static let increasedContrastBackgroundAlpha: CGFloat = 0.34

    static func effectiveDifferentiateWithoutColor(for snapshot: ThemeSnapshot) -> Bool {
        DevTypeAccessibility.differentiateWithoutColorOverride ?? snapshot.differentiateWithoutColor
    }

    static func effectiveIncreaseContrast(for snapshot: ThemeSnapshot) -> Bool {
        DevTypeAccessibility.increaseContrastOverride ?? snapshot.increaseContrast
    }

    static func backgroundAlpha(for snapshot: ThemeSnapshot = ThemeEngine.currentSnapshot) -> CGFloat {
        effectiveIncreaseContrast(for: snapshot)
            ? increasedContrastBackgroundAlpha
            : standardBackgroundAlpha
    }

    /// Builds attributed-string highlight attributes for the active spoken word.
    static func attributes(
        snapshot: ThemeSnapshot = ThemeEngine.currentSnapshot,
        foregroundColor: NSColor,
        includeBackground: Bool,
        font: NSFont? = nil,
        underlineColor: NSColor? = nil
    ) -> [NSAttributedString.Key: Any] {
        var result: [NSAttributedString.Key: Any] = [
            .foregroundColor: foregroundColor
        ]
        if let font {
            result[.font] = font
        }
        if includeBackground {
            result[.backgroundColor] = DevTypeTheme.accent.withAlphaComponent(backgroundAlpha(for: snapshot))
        }
        if effectiveDifferentiateWithoutColor(for: snapshot) {
            result[.underlineStyle] = NSUnderlineStyle.single.rawValue
            result[.underlineColor] = underlineColor ?? foregroundColor
        }
        return result
    }
}
