import AppKit

/// The four variants of one `Colors.xcassets` colorset: Light, Dark, High Contrast Light and
/// High Contrast Dark.
struct ThemeColorVariants {
    let light: NSColor
    let dark: NSColor
    let highContrastLight: NSColor
    let highContrastDark: NSColor
}

extension DevTypeTheme {
    /// The colorset values of `Resources/Colors.xcassets`, by colorset name. `catalogColor` needs
    /// them for the high-contrast variants AppKit will not resolve from the catalog while the system
    /// Increase Contrast setting is off (a ThemeEngine-simulated or overridden contrast snapshot).
    /// `ThemePaletteCatalogParityTests` fails when a value here and its colorset disagree.
    static let palette: [String: ThemeColorVariants] = [
        "accent": ThemeColorVariants(
            light: NSColor(srgbRed: 0.73, green: 0.11, blue: 0.11, alpha: 1.0),
            dark: NSColor(srgbRed: 0.86, green: 0.15, blue: 0.15, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.58, green: 0.06, blue: 0.06, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.96, green: 0.28, blue: 0.26, alpha: 1.0)
        ),
        "accentBright": ThemeColorVariants(
            light: NSColor(srgbRed: 0.8, green: 0.13, blue: 0.11, alpha: 1.0),
            dark: NSColor(srgbRed: 0.95, green: 0.29, blue: 0.24, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.64, green: 0.08, blue: 0.07, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 1.0, green: 0.42, blue: 0.37, alpha: 1.0)
        ),
        "accentDeep": ThemeColorVariants(
            light: NSColor(srgbRed: 0.4, green: 0.05, blue: 0.05, alpha: 1.0),
            dark: NSColor(srgbRed: 0.48, green: 0.07, blue: 0.07, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.3, green: 0.03, blue: 0.03, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.62, green: 0.11, blue: 0.11, alpha: 1.0)
        ),
        "accentMid": ThemeColorVariants(
            light: NSColor(srgbRed: 0.58, green: 0.09, blue: 0.09, alpha: 1.0),
            dark: NSColor(srgbRed: 0.68, green: 0.11, blue: 0.1, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.45, green: 0.05, blue: 0.05, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.82, green: 0.18, blue: 0.16, alpha: 1.0)
        ),
        "cardBackground": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.045),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.055),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.085),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.105)
        ),
        "cardBackgroundSolid": ThemeColorVariants(
            light: NSColor(srgbRed: 1.0, green: 0.995, blue: 0.99, alpha: 1.0),
            dark: NSColor(srgbRed: 0.125, green: 0.067, blue: 0.055, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.09, green: 0.045, blue: 0.038, alpha: 1.0)
        ),
        "diffDeleteBackground": ThemeColorVariants(
            light: NSColor(srgbRed: 0.85, green: 0.14, blue: 0.14, alpha: 0.12),
            dark: NSColor(srgbRed: 0.95, green: 0.24, blue: 0.22, alpha: 0.18),
            highContrastLight: NSColor(srgbRed: 0.8, green: 0.1, blue: 0.1, alpha: 0.18),
            highContrastDark: NSColor(srgbRed: 0.95, green: 0.24, blue: 0.22, alpha: 0.26)
        ),
        "diffDeleteForeground": ThemeColorVariants(
            light: NSColor(srgbRed: 0.64, green: 0.07, blue: 0.07, alpha: 1.0),
            dark: NSColor(srgbRed: 1.0, green: 0.56, blue: 0.54, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.42, green: 0.02, blue: 0.02, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 1.0, green: 0.72, blue: 0.7, alpha: 1.0)
        ),
        "diffInsertBackground": ThemeColorVariants(
            light: NSColor(srgbRed: 0.12, green: 0.62, blue: 0.26, alpha: 0.12),
            dark: NSColor(srgbRed: 0.18, green: 0.76, blue: 0.34, alpha: 0.18),
            highContrastLight: NSColor(srgbRed: 0.1, green: 0.56, blue: 0.22, alpha: 0.18),
            highContrastDark: NSColor(srgbRed: 0.18, green: 0.76, blue: 0.34, alpha: 0.26)
        ),
        "diffInsertForeground": ThemeColorVariants(
            light: NSColor(srgbRed: 0.05, green: 0.42, blue: 0.16, alpha: 1.0),
            dark: NSColor(srgbRed: 0.46, green: 0.92, blue: 0.56, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.01, green: 0.26, blue: 0.07, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.66, green: 0.98, blue: 0.72, alpha: 1.0)
        ),
        "editorWellBackground": ThemeColorVariants(
            light: NSColor(srgbRed: 0.16, green: 0.11, blue: 0.09, alpha: 0.055),
            dark: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.24),
            highContrastLight: NSColor(srgbRed: 0.16, green: 0.11, blue: 0.09, alpha: 0.1),
            highContrastDark: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.38)
        ),
        "editorWellBackgroundStrong": ThemeColorVariants(
            light: NSColor(srgbRed: 0.16, green: 0.11, blue: 0.09, alpha: 0.075),
            dark: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.28),
            highContrastLight: NSColor(srgbRed: 0.16, green: 0.11, blue: 0.09, alpha: 0.13),
            highContrastDark: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.44)
        ),
        "focusRingHighContrast": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.94),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ),
        "hairline": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.1),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.1),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.34),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.34)
        ),
        "rowSeparator": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.08),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.06),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.24),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.24)
        ),
        "starterChipBorder": ThemeColorVariants(
            light: NSColor(srgbRed: 0.73, green: 0.11, blue: 0.11, alpha: 0.35),
            dark: NSColor(srgbRed: 0.86, green: 0.15, blue: 0.15, alpha: 0.35),
            highContrastLight: NSColor(srgbRed: 0.58, green: 0.06, blue: 0.06, alpha: 0.65),
            highContrastDark: NSColor(srgbRed: 0.96, green: 0.28, blue: 0.26, alpha: 0.68)
        ),
        "starterChipBorderHover": ThemeColorVariants(
            light: NSColor(srgbRed: 0.73, green: 0.11, blue: 0.11, alpha: 0.65),
            dark: NSColor(srgbRed: 0.86, green: 0.15, blue: 0.15, alpha: 0.65),
            highContrastLight: NSColor(srgbRed: 0.58, green: 0.06, blue: 0.06, alpha: 0.9),
            highContrastDark: NSColor(srgbRed: 0.96, green: 0.28, blue: 0.26, alpha: 0.92)
        ),
        "starterChipSelectedFill": ThemeColorVariants(
            light: NSColor(srgbRed: 0.73, green: 0.11, blue: 0.11, alpha: 0.2),
            dark: NSColor(srgbRed: 0.86, green: 0.15, blue: 0.15, alpha: 0.2),
            highContrastLight: NSColor(srgbRed: 0.58, green: 0.06, blue: 0.06, alpha: 0.3),
            highContrastDark: NSColor(srgbRed: 0.96, green: 0.28, blue: 0.26, alpha: 0.32)
        ),
        "statusBlue": ThemeColorVariants(
            light: NSColor(srgbRed: 0.06, green: 0.38, blue: 0.8, alpha: 1.0),
            dark: NSColor(srgbRed: 0.35, green: 0.65, blue: 1.0, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.02, green: 0.26, blue: 0.64, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.5, green: 0.76, blue: 1.0, alpha: 1.0)
        ),
        "statusGray": ThemeColorVariants(
            light: NSColor(srgbRed: 0.42, green: 0.42, blue: 0.42, alpha: 1.0),
            dark: NSColor(srgbRed: 0.62, green: 0.62, blue: 0.62, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.28, green: 0.28, blue: 0.28, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.78, green: 0.78, blue: 0.78, alpha: 1.0)
        ),
        "statusGreen": ThemeColorVariants(
            light: NSColor(srgbRed: 0.09, green: 0.55, blue: 0.24, alpha: 1.0),
            dark: NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.05, green: 0.42, blue: 0.16, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.32, green: 0.93, blue: 0.48, alpha: 1.0)
        ),
        "statusOrange": ThemeColorVariants(
            light: NSColor(srgbRed: 0.68, green: 0.4, blue: 0.02, alpha: 1.0),
            dark: NSColor(srgbRed: 1.0, green: 0.62, blue: 0.1, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.54, green: 0.3, blue: 0.0, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 1.0, green: 0.74, blue: 0.28, alpha: 1.0)
        ),
        "statusPurple": ThemeColorVariants(
            light: NSColor(srgbRed: 0.55, green: 0.2, blue: 0.85, alpha: 1.0),
            dark: NSColor(srgbRed: 0.75, green: 0.35, blue: 0.95, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.42, green: 0.1, blue: 0.68, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.85, green: 0.52, blue: 1.0, alpha: 1.0)
        ),
        "subtleControlBorder": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.18),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.13),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.42),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.36)
        ),
        "subtleControlBorderHover": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.28),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.2),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.56),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.5)
        ),
        "subtleControlFill": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.055),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.05),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.1),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.1)
        ),
        "subtleControlFillHover": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.1),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.085),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.16),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
        ),
        "swatchSelectionRing": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.85),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.9),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ),
        "textPrimary": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.92),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ),
        "textSecondary": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.7),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.74),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.88),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.9)
        ),
        "textTertiary": ThemeColorVariants(
            light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.62),
            dark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.6),
            highContrastLight: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.78),
            highContrastDark: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.78)
        ),
        "windowBackground": ThemeColorVariants(
            light: NSColor(srgbRed: 0.968, green: 0.96, blue: 0.956, alpha: 1.0),
            dark: NSColor(srgbRed: 0.055, green: 0.026, blue: 0.022, alpha: 1.0),
            highContrastLight: NSColor(srgbRed: 0.99, green: 0.988, blue: 0.986, alpha: 1.0),
            highContrastDark: NSColor(srgbRed: 0.025, green: 0.012, blue: 0.01, alpha: 1.0)
        )
    ]
}
