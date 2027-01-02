import AppKit
import ObjectiveC

// MARK: - Crimson Glass Design System
//
// DevType's visual language: deep crimson accents floating on warm, near-black
// glass. On macOS 26+ surfaces use Liquid Glass via PanelSurfaceCoordinator; older
// systems fall back to NSVisualEffectView / solid tinted cards.

/// §5.3: appearance test used by every dynamic colour below.
extension NSAppearance {
    /// True only for an appearance AppKit really resolved as high contrast (system Increase
    /// Contrast on). Requested by name while the setting is off, these appearances degrade to
    /// Aqua / Dark Aqua, so this is not a substitute for ThemeEngine's contrast snapshot.
    var dtIsHighContrast: Bool {
        guard let match = bestMatch(from: [
            NSAppearance.Name.aqua,
            NSAppearance.Name.darkAqua,
            NSAppearance.Name.accessibilityHighContrastAqua,
            NSAppearance.Name.accessibilityHighContrastDarkAqua
        ]) else { return false }
        return match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
    }

    /// True for Dark Aqua and its high-contrast variant.
    var dtIsDark: Bool {
        let darkNames: [NSAppearance.Name] = [
            NSAppearance.Name.darkAqua,
            NSAppearance.Name.accessibilityHighContrastDarkAqua
        ]
        guard let match = bestMatch(from: [
            NSAppearance.Name.aqua,
            NSAppearance.Name.darkAqua,
            NSAppearance.Name.accessibilityHighContrastAqua,
            NSAppearance.Name.accessibilityHighContrastDarkAqua
        ]) else { return false }
        return darkNames.contains(match)
    }
}

enum DevTypeTheme {
    // MARK: Palette — §5.3: dynamic, resolves per appearance
    //
    // These used to be fixed `calibratedRed:` literals, and `styleWindow` /
    // `styleFloatingPanel` forced `NSAppearance(named: .darkAqua)` on every
    // window — so a Light Mode user got a black window and Increase Contrast did
    // nothing. Each colour is now an `NSColor(name:dynamicProvider:)` that picks
    // a light or dark variant from the appearance in force.
    //
    // Caveat worth knowing at call sites: `.cgColor` on a dynamic colour resolves
    // against `NSAppearance.current` at *access* time, so a layer that caches a
    // CGColor freezes at the appearance it was built under. Views that need to
    // track live should draw with NSColor, or rebuild on
    // `viewDidChangeEffectiveAppearance`.

    /// Name of the SwiftPM resource bundle carrying `DevTypeAppCore`'s compiled Asset Catalog.
    static let resourceBundleName = "DevType_DevTypeAppCore"

    /// Locates `DevType_DevTypeAppCore.bundle` in both packaged `.app` builds (`Contents/Resources`)
    /// and SwiftPM build/test trees (`Bundle.module`).
    static func resourceBundle() -> Bundle {
        let file = resourceBundleName + ".bundle"
        let candidates = [Bundle.main.resourceURL, Bundle.main.bundleURL]
        for candidate in candidates {
            if let url = candidate?.appendingPathComponent(file), let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return Bundle.module
    }

    private static let colorBundle: Bundle = resourceBundle()

    /// A semantic colour from `Colors.xcassets` that follows both the appearance it is drawn
    /// under and ThemeEngine's contrast snapshot.
    ///
    /// The catalog alone only tracks the drawing appearance, and AppKit hands out a high-contrast
    /// appearance only while the system Increase Contrast setting is on: `NSAppearance(named:
    /// .accessibilityHighContrast…)` otherwise degrades to plain Aqua / Dark Aqua. So a contrast
    /// state that comes from ThemeEngine rather than the system (`applySimulatedSnapshot`,
    /// `DevTypeAccessibility.increaseContrastOverride`) would never reach a catalog colour. Under a
    /// genuinely high-contrast appearance, or with contrast off, the catalog colour is returned and
    /// AppKit resolves it; when the snapshot asks for contrast the appearance cannot express, the
    /// colorset's high-contrast variant comes from `palette` (kept equal to the catalog by
    /// `ThemePaletteCatalogParityTests`). The result is an `NSColor(name:dynamicProvider:)`, so
    /// `withAlphaComponent` and `.cgColor` taken from it keep tracking the appearance.
    static func catalogColor(_ name: String) -> NSColor {
        guard let variants = palette[name] else {
            preconditionFailure("DevTypeTheme.palette has no entry for colorset \(name)")
        }
        let catalog = NSColor(named: NSColor.Name(name), bundle: colorBundle)
        return NSColor(name: NSColor.Name("devtype." + name)) { appearance in
            let dark = appearance.dtIsDark
            if appearance.dtIsHighContrast {
                return catalog ?? (dark ? variants.highContrastDark : variants.highContrastLight)
            }
            if ThemeEngine.currentSnapshot.increaseContrast || DevTypeAccessibility.increaseContrast {
                return dark ? variants.highContrastDark : variants.highContrastLight
            }
            return catalog ?? (dark ? variants.dark : variants.light)
        }
    }

    /// Builds a two-variant dynamic colour.
    static func dynamic(_ name: String, light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: NSColor.Name("devtype." + name)) { appearance in
            appearance.dtIsDark ? dark : light
        }
    }

    /// White-on-dark / black-on-light overlay at a given alpha.
    /// Replaces the many hardcoded `NSColor.white.withAlphaComponent(…)` fills
    /// that vanished entirely under a light appearance.
    static func contrastOverlay(_ alpha: CGFloat) -> NSColor {
        dynamic(
            "overlay\(Int(alpha * 1000))",
            light: NSColor(calibratedWhite: 0, alpha: alpha),
            dark: NSColor(calibratedWhite: 1, alpha: alpha)
        )
    }

    /// Pressed-state shade drawn over a control: black in both appearances, so a press
    /// darkens the control the way DevTypeTheme's own capsule buttons do. Use
    /// `contrastOverlay(_:)` instead for fills that must stay visible in Dark Mode.
    static func pressedOverlay(_ alpha: CGFloat) -> NSColor {
        NSColor.black.withAlphaComponent(alpha)
    }

    static let accent = catalogColor("accent")
    static let accentBright = catalogColor("accentBright")
    static let accentDeep = catalogColor("accentDeep")
    static let accentMid = catalogColor("accentMid")

    static let windowBackground = catalogColor("windowBackground")
    static let cardBackground = catalogColor("cardBackground")
    static let cardBackgroundSolid = catalogColor("cardBackgroundSolid")
    /// §5.2: Increase Contrast strengthens the rule via Asset Catalog High Contrast appearances.
    static let hairline = catalogColor("hairline")

    /// Recessed surface fill for multiline text editors and inset preview blocks.
    /// Warm light inset in Light Mode; deep dark inset in Dark Mode.
    static let editorWellBackground = catalogColor("editorWellBackground")

    /// Slightly stronger recessed fill for expansion preview strips, lab editors,
    /// and read-only diagnostic/identity blocks.
    static let editorWellBackgroundStrong = catalogColor("editorWellBackgroundStrong")

    /// Subtle control fill for unselected toggle chips, icon picker cells,
    /// secondary icon buttons, and conflict item containers.
    static let subtleControlFill = catalogColor("subtleControlFill")

    /// Hover fill paired with `subtleControlFill`.
    static let subtleControlFillHover = catalogColor("subtleControlFillHover")

    /// Subtle control outline for unselected toggle chips and card items.
    static let subtleControlBorder = catalogColor("subtleControlBorder")

    /// Hover outline paired with `subtleControlBorder`.
    static let subtleControlBorderHover = catalogColor("subtleControlBorderHover")

    /// High-contrast ring around a selected color swatch so it stays legible
    /// against both light and dark card backgrounds.
    static let swatchSelectionRing = catalogColor("swatchSelectionRing")

    /// High-contrast keyboard focus ring used when macOS Increase Contrast is enabled.
    static let focusRingHighContrast = catalogColor("focusRingHighContrast")

    /// Subtle row divider inside snippet lists; strengthens under Increase Contrast.
    static let rowSeparator = catalogColor("rowSeparator")

    // §5.3: `textTertiary` was `white @ 0.40` over `#0E0706` ≈ 3:1 — below WCAG AA
    // 4.5:1 at the 10–11pt sizes it is used at (search rows, footer hints, group
    // counts). Raised to ~7:1 in both appearances.
    static let textPrimary = catalogColor("textPrimary")
    static let textSecondary = catalogColor("textSecondary")
    static let textTertiary = catalogColor("textTertiary")

    static let statusGreen = catalogColor("statusGreen")
    static let statusOrange = catalogColor("statusOrange")
    static let statusGray = catalogColor("statusGray")
    /// Blue used for the Secure Input state (was inlined in AppDelegate).
    static let statusBlue = catalogColor("statusBlue")
    static let statusPurple = catalogColor("statusPurple")

    /// WCAG-verified foreground and tinted background tokens for word-level AI diffs.
    static let diffDeleteForeground = catalogColor("diffDeleteForeground")
    static let diffDeleteBackground = catalogColor("diffDeleteBackground")
    static let diffInsertForeground = catalogColor("diffInsertForeground")
    static let diffInsertBackground = catalogColor("diffInsertBackground")

    /// Accent-tinted surface and border tokens for `StarterTriggerChipButton`.
    static let starterChipSelectedFill = catalogColor("starterChipSelectedFill")
    static let starterChipBorder = catalogColor("starterChipBorder")
    static let starterChipBorderHover = catalogColor("starterChipBorderHover")

    // MARK: Legacy aliases (kept so older call sites compile)

    static let redPrimary   = accent
    static let redBright    = accentBright
    static let redDark      = accentDeep
    static let redSubtle    = accent.withAlphaComponent(0.16)
    static let redBorder    = accent.withAlphaComponent(0.38)
    static let redGlow      = accent.withAlphaComponent(0.25)
    static let backgroundDark = windowBackground
    static let cardDark     = cardBackgroundSolid
    static var cardBorder: NSColor { hairline }
    static let textBright   = textPrimary
    static let textMuted    = textSecondary
    static let greenStatus  = statusGreen

    // MARK: Radii

    enum Radius {
        static let panel: CGFloat = 22
        static let card: CGFloat = 14
        static let control: CGFloat = 9
    }

    // MARK: Group tag colors

    /// Preset swatches offered in the group editor (hex strings).
    static let groupColorPalette: [String] = [
        "#DC2626", "#F97316", "#FACC15", "#30D159",
        "#0A84FF", "#BF5AF2", "#FF375F", "#8E8E93"
    ]

    /// Inverse of `colorFromHex`. Converting is required — an `NSColorWell` hands back whatever
    /// space the system picker was in, and reading `redComponent` off a non-RGB colour traps
    /// rather than converting.
    ///
    /// **Calibrated, not sRGB**, because that is what `colorFromHex` builds with. Converting to
    /// sRGB here instead shifted every channel on the way back: `#DC2626` returned as `#E53D31`,
    /// so re-picking a palette colour would quietly restyle the group. The two functions have to
    /// agree on a space to be inverses of each other; which space the palette *should* have used
    /// is a separate question this does not answer.
    static func hexFromColor(_ color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.genericRGB) else { return "" }
        let r = Int((rgb.redComponent * 255).rounded())
        let g = Int((rgb.greenComponent * 255).rounded())
        let b = Int((rgb.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    /// Parses "#RRGGBB" (or "RRGGBB") into an NSColor; nil when invalid/empty.
    static func colorFromHex(_ hex: String) -> NSColor? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        return NSColor(
            calibratedRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    /// Hex string for a palette color (round-trips `colorFromHex`).
    static func hex(from color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.deviceRGB) else { return "" }
        return String(
            format: "#%02X%02X%02X",
            Int((rgb.redComponent * 255).rounded()),
            Int((rgb.greenComponent * 255).rounded()),
            Int((rgb.blueComponent * 255).rounded())
        )
    }

    /// Sidebar tint for a group: custom tag color, or accent when unset/disabled handled by caller.
    static func tint(forGroupColorHex colorHex: String) -> NSColor {
        colorFromHex(colorHex) ?? accent
    }

    // MARK: Typography

    static func font(_ style: DevTypeTextStyle, _ weight: NSFont.Weight = .regular) -> NSFont {
        ThemeEngine.currentSnapshot.font(for: style, weight: weight, family: .system)
    }

    static func mono(_ style: DevTypeTextStyle, _ weight: NSFont.Weight = .regular) -> NSFont {
        ThemeEngine.currentSnapshot.font(for: style, weight: weight, family: .monospaced)
    }

    static func monospacedDigit(_ style: DevTypeTextStyle, _ weight: NSFont.Weight = .regular) -> NSFont {
        ThemeEngine.currentSnapshot.font(for: style, weight: weight, family: .monospacedDigit)
    }

    // MARK: SF Symbols

    /// §5.1: every symbol carries a real `accessibilityDescription`.
    ///
    /// This used to pass `accessibilityDescription: nil` for *every* symbol in the
    /// app. Callers may override with `description:`; otherwise
    /// `DevTypeAccessibility.symbolDescription(_:)` supplies a curated localized
    /// label, falling back to a humanized form of the SF Symbol name.
    static func symbol(
        _ name: String,
        size: CGFloat = 13,
        weight: NSFont.Weight = .medium,
        color: NSColor? = nil,
        description: String? = nil
    ) -> NSImage? {
        var config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        if let color {
            config = config.applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        }
        let label = description ?? DevTypeAccessibility.symbolDescription(name)
        return NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(config)
    }

    /// Template symbol suitable for NSMenuItem images (adopts menu text color).
    /// §5.1: labelled — a menu item image with no description is announced as
    /// an unlabeled image next to the item title.
    static func menuIcon(_ name: String, description: String? = nil) -> NSImage? {
        let label = description ?? DevTypeAccessibility.symbolDescription(name)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        image?.isTemplate = true
        return image
    }

    /// Symbol with the tint **baked into the bitmap** (non-template).
    ///
    /// Palette-configured symbol images can be re-rendered through the
    /// vibrancy/template path when placed in image views inside glass
    /// (`NSVisualEffectView` / Liquid Glass) surfaces, which flips
    /// their colors — the "inverted icon" bug. Compositing the tint with
    /// `.sourceAtop` produces a final bitmap nothing downstream can reinterpret.
    static func tintedSymbol(
        _ name: String,
        size: CGFloat = 13,
        weight: NSFont.Weight = .medium,
        color: NSColor,
        description: String? = nil
    ) -> NSImage? {
        // §5.1: real accessibility description instead of `nil`.
        let label = description ?? DevTypeAccessibility.symbolDescription(name)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return nil }
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = label
        return image
    }


    // MARK: Brand imagery

    /// Loads the crisp 3D logo from the Resources bundle.
    static func load3DLogoImage(size: NSSize = NSSize(width: 48, height: 48)) -> NSImage? {
        var foundPath: String?
        if let path = Bundle.main.path(forResource: "AppIcon", ofType: "png") {
            foundPath = path
        } else if let path = Bundle.main.path(forResource: "AppIcon", ofType: "jpg") {
            foundPath = path
        } else if let path = Bundle.main.path(forResource: "StatusIcon", ofType: "png") {
            foundPath = path
        } else {
            let directPath = (Bundle.main.bundlePath as NSString).appendingPathComponent("Contents/Resources/AppIcon.png")
            if FileManager.default.fileExists(atPath: directPath) {
                foundPath = directPath
            }
        }

        if let path = foundPath, let image = NSImage(contentsOfFile: path) {
            image.size = size
            return image
        }
        return nil
    }

    // MARK: Menu-bar mark

    /// Canonical menu-bar icon metrics. The badge is a fixed size and the canvas
    /// grows to the right *only* to make room for it, so the monogram occupies the
    /// same rect either way and the icon never shifts for a mere change of glyph.
    private enum StatusMark {
        static let height: CGFloat = 18
        /// Square the monogram is fitted into; the `D` is 0.9 as wide as it is tall.
        static let markRect = NSRect(x: 0, y: 1.5, width: 15, height: 15)
        static let badgeDiameter: CGFloat = 9
        /// Transparent gap punched between mark and badge so the badge reads as a
        /// badge over any menu-bar backdrop, not just a dark one.
        static let badgeGap: CGFloat = 1.1
        static let badgedWidth: CGFloat = 22
        static var badgeRect: NSRect {
            NSRect(
                x: badgedWidth - badgeDiameter,
                y: 0,
                width: badgeDiameter,
                height: badgeDiameter
            )
        }
        static func canvas(badged: Bool) -> NSSize {
            NSSize(width: badged ? badgedWidth : markRect.width, height: height)
        }
    }

    /// DevType's monogram as vector geometry: a `D` whose counter holds the code
    /// chevron, laid out on a 90×100 grid (y-up) and fitted into `rect`.
    ///
    /// The menu-bar icon used to be `Resources/StatusIcon.png` — a 36px raster of
    /// the glossy 3D app icon — scaled into an 18pt slot. That is exactly enough
    /// pixels for a 2× display and none above it, and the artwork is a near-black
    /// rounded square with bevels and glow, so it read as a smudge on a dark menu
    /// bar, a sticker on a light one, and mush at any size. Vector geometry filled
    /// with a colour resolved from the drawing appearance is crisp at every scale
    /// factor and flips with the menu bar.
    private static func brandMarkPath(in rect: NSRect) -> NSBezierPath {
        let scale = min(rect.width / 90, rect.height / 100)
        var transform = AffineTransform(
            translationByX: rect.midX - 45 * scale,
            byY: rect.midY - 50 * scale
        )
        transform.scale(scale)

        func at(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }

        // Outer contour: flat left stem with softened corners, round right bowl.
        let path = NSBezierPath()
        path.move(to: at(6, 100))
        path.line(to: at(38, 100))
        path.curve(to: at(90, 50), controlPoint1: at(66, 100), controlPoint2: at(90, 78))
        path.curve(to: at(38, 0), controlPoint1: at(90, 22), controlPoint2: at(66, 0))
        path.line(to: at(6, 0))
        path.curve(to: at(0, 6), controlPoint1: at(2.7, 0), controlPoint2: at(0, 2.7))
        path.line(to: at(0, 94))
        path.curve(to: at(6, 100), controlPoint1: at(0, 97.3), controlPoint2: at(2.7, 100))
        path.close()

        // Counter: the same contour inset by the stroke weight, cut out even-odd.
        let weight: CGFloat = 16
        path.move(to: at(weight, 100 - weight))
        path.line(to: at(38, 100 - weight))
        path.curve(
            to: at(90 - weight, 50),
            controlPoint1: at(62, 100 - weight),
            controlPoint2: at(90 - weight, 76)
        )
        path.curve(
            to: at(38, weight),
            controlPoint1: at(90 - weight, 24),
            controlPoint2: at(62, weight)
        )
        path.line(to: at(weight, weight))
        path.close()

        // The chevron inside the counter — the app icon's `</>` reduced to the one
        // stroke that still reads at 18pt. Six points: outer V, then inner V back.
        path.move(to: at(29, 75))
        path.line(to: at(65, 50))
        path.line(to: at(29, 25))
        path.line(to: at(29, 38.4))
        path.line(to: at(45.7, 50))
        path.line(to: at(29, 61.6))
        path.close()

        path.windingRule = .evenOdd
        path.transform(using: transform)
        return path
    }

    /// Draws the engine-state badge: a tinted disc carrying a vector glyph.
    ///
    /// §5.2: colour is not the only channel. The glyph used to be a text
    /// character (`‖`, `◍`, `✕`) set at 8pt inside a 10pt circle, where `◍`
    /// collapsed into a blob and every glyph was drawn in fixed near-black
    /// regardless of the disc behind it. These are drawn as geometry instead, in
    /// whichever of black/white contrasts with the resolved tint, so the state
    /// survives greyscale, colour-blind vision, and Differentiate Without Color.
    private static func drawStatusBadge(_ kind: EngineDisplayStatusKind, tint: NSColor, in rect: NSRect) {
        tint.setFill()
        NSBezierPath(ovalIn: rect).fill()

        let resolved = tint.usingColorSpace(.sRGB)
        let luminance = resolved.map {
            0.2126 * $0.redComponent + 0.7152 * $0.greenComponent + 0.0722 * $0.blueComponent
        } ?? 0.5
        let ink: NSColor = luminance > 0.5 ? .black : .white
        ink.setFill()
        ink.setStroke()

        // Glyphs are specified on a 10-unit grid so they scale with the badge.
        let unit = rect.width / 10
        let cx = rect.midX, cy = rect.midY
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }

        switch kind {
        case .active:
            // A bare disc is the "●" of the quiet state — nothing to stamp.
            break
        case .paused:
            let barWidth = 1.4 * unit, barHeight = 4.6 * unit, gap = 1.3 * unit
            NSBezierPath(rect: NSRect(
                x: cx - gap / 2 - barWidth, y: cy - barHeight / 2,
                width: barWidth, height: barHeight
            )).fill()
            NSBezierPath(rect: NSRect(
                x: cx + gap / 2, y: cy - barHeight / 2,
                width: barWidth, height: barHeight
            )).fill()
        case .muted:
            let arm = 2.2 * unit
            let slash = NSBezierPath()
            slash.move(to: point(cx - arm, cy - arm))
            slash.line(to: point(cx + arm, cy + arm))
            slash.lineWidth = 1.6 * unit
            slash.lineCapStyle = .round
            slash.stroke()
        case .secure:
            let ring = NSBezierPath(ovalIn: NSRect(
                x: cx - 2.6 * unit, y: cy - 2.6 * unit,
                width: 5.2 * unit, height: 5.2 * unit
            ))
            ring.lineWidth = 1.5 * unit
            ring.stroke()
        case .needsPermissions:
            let barWidth = 1.6 * unit
            NSBezierPath(rect: NSRect(
                x: cx - barWidth / 2, y: cy - 0.4 * unit,
                width: barWidth, height: 3.2 * unit
            )).fill()
            NSBezierPath(ovalIn: NSRect(
                x: cx - barWidth / 2, y: cy - 2.9 * unit,
                width: barWidth, height: barWidth
            )).fill()
        case .tapFailed:
            let arm = 1.9 * unit
            let cross = NSBezierPath()
            cross.move(to: point(cx - arm, cy - arm))
            cross.line(to: point(cx + arm, cy + arm))
            cross.move(to: point(cx - arm, cy + arm))
            cross.line(to: point(cx + arm, cy - arm))
            cross.lineWidth = 1.5 * unit
            cross.lineCapStyle = .round
            cross.stroke()
        }
    }

    /// Menu-bar icon: the monogram with an engine-state badge in the corner.
    ///
    /// The image is not a template — the badge carries colour that templating
    /// would flatten — so the monogram is filled with `NSColor.labelColor`
    /// resolved inside the drawing handler. AppKit re-runs that handler under the
    /// destination's appearance, so the mark tracks a light or dark menu bar the
    /// way a template image would. `cacheMode = .never` keeps a cached rendition
    /// from freezing the icon at the appearance it was first drawn under.
    ///
    /// Appearance is the only thing AppKit resolves for us. A status button does
    /// *not* flip its effective appearance while its menu is open — measured, not
    /// assumed: `effectiveAppearance` stays `NSAppearanceNameAqua` with
    /// `isHighlighted == true`. Only template images get the system's inversion,
    /// which is why the selection fill is dark under a light menu bar. So the
    /// caller tells us when the menu is open and the mark switches to
    /// `selectedMenuItemTextColor` (white in both appearances), the same ink
    /// AppKit draws over a selected menu background. The old raster icon had no
    /// such handling and sank into the selection.
    ///
    /// §5.2: `badge` carries the glyph *and* its tint together — a badge is never
    /// one without the other — and `accessibilityLabel` carries the state for
    /// VoiceOver, so colour is one of three channels rather than the only one.
    ///
    /// A `nil` badge is the bare monogram, which is how the plain working state is
    /// drawn: an indicator that is present whenever nothing is wrong says nothing,
    /// and it competed with the states that do need attention. Absence is still a
    /// channel — every state that is not "plainly working" badges loudly — and the
    /// text title, tooltip and AX value still name the state for anyone who cannot
    /// or does not want to read it off a shape.
    static func statusItemImage(
        badge: (kind: EngineDisplayStatusKind, tint: NSColor)?,
        highlighted: Bool = false,
        accessibilityLabel: String? = nil
    ) -> NSImage {
        let image = NSImage(size: StatusMark.canvas(badged: badge != nil), flipped: false) { rect in
            let ink = highlighted ? NSColor.selectedMenuItemTextColor : NSColor.labelColor

            guard let badge else {
                ink.setFill()
                brandMarkPath(in: StatusMark.markRect).fill()
                return true
            }

            let badgeRect = StatusMark.badgeRect

            // Punch the badge's clearance out of the mark rather than laying an
            // opaque ring over it: a ring has to pick a colour, and the old
            // black-at-55% ring was invisible on a dark menu bar.
            NSGraphicsContext.saveGraphicsState()
            let clip = NSBezierPath(rect: rect.insetBy(dx: -4, dy: -4))
            clip.append(NSBezierPath(
                ovalIn: badgeRect.insetBy(dx: -StatusMark.badgeGap, dy: -StatusMark.badgeGap)
            ))
            clip.windingRule = .evenOdd
            clip.addClip()
            ink.setFill()
            brandMarkPath(in: StatusMark.markRect).fill()
            NSGraphicsContext.restoreGraphicsState()

            drawStatusBadge(badge.kind, tint: badge.tint, in: badgeRect)
            return true
        }
        image.isTemplate = false
        image.cacheMode = .never
        if let accessibilityLabel { image.accessibilityDescription = accessibilityLabel }
        return image
    }

    // MARK: Window chrome

    /// Unified window chrome: transparent title bar, full-size content, themed
    /// background. Content should reserve ~34pt at the top for the traffic-light
    /// strip.
    ///
    /// §5.3: no longer forces `NSAppearance(named: .darkAqua)`. The window follows
    /// the system appearance and the palette above resolves per appearance, so a
    /// Light Mode user gets a light window instead of a black one.
    static func styleWindow(_ window: NSWindow, title: String) {
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.backgroundColor = windowBackground
        window.appearance = nil
        window.isMovableByWindowBackground = true
        window.toolbar = nil
        // §5.1: the window is the AX container for its content; give it a real title
        // even though `titleVisibility` hides the chrome text.
        window.setAccessibilityTitle(title)
    }

    /// Chrome for floating borderless panels (search / fill-in): transparent,
    /// shadowed, rounded by the glass content view.
    /// §5.3: appearance is inherited, not forced to dark.
    static func styleFloatingPanel(_ panel: NSPanel) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = nil
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
    }

    // MARK: Shared building blocks

    static func makeLabel(
        _ text: String,
        style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system,
        color: NSColor,
        wrapping: Bool = false
    ) -> NSTextField {
        ThemedLabel(
            text: text,
            style: style,
            weight: weight,
            family: family,
            color: color,
            wrapping: wrapping
        )
    }

    static func makePopUpButton(
        frame: NSRect = .zero,
        pullsDown: Bool = false,
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: frame, pullsDown: pullsDown)
        popup.dtBindFont(style: style, weight: weight, family: family)
        return popup
    }

    static func makeSearchField(
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSSearchField {
        let field = NSSearchField()
        field.dtBindFont(style: style, weight: weight, family: family)
        return field
    }

    static func makeSegmentedControl(
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.dtBindFont(style: style, weight: weight, family: family)
        return control
    }

    static func makeSegmentedControl(
        labels: [String],
        trackingMode: NSSegmentedControl.SwitchTracking,
        target: AnyObject?,
        action: Selector?,
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: labels,
            trackingMode: trackingMode,
            target: target,
            action: action
        )
        control.dtBindFont(style: style, weight: weight, family: family)
        return control
    }

    static func makeButton(
        title: String,
        target: AnyObject?,
        action: Selector?,
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.dtBindFont(style: style, weight: weight, family: family)
        return button
    }

    static func makeButton(
        checkboxWithTitle title: String,
        target: AnyObject?,
        action: Selector?,
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: target, action: action)
        button.dtBindFont(style: style, weight: weight, family: family)
        return button
    }

    static func makeButton(
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> NSButton {
        let button = NSButton()
        button.dtBindFont(style: style, weight: weight, family: family)
        return button
    }

    /// The small semibold label above a field. Both editor sheets had a byte-identical
    /// private `caption(_:)`; it is one styling decision, not two.
    static func makeFieldCaption(_ text: String) -> NSTextField {
        let label = makeLabel(text, style: .caption2, weight: .semibold, color: textSecondary)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    /// A glass card already sized by AutoLayout. The two permission controllers each had a
    /// byte-identical private `makeCard()`; the other card sites vary their tint and alpha
    /// deliberately and pass their own.
    static func makeGlassCard(
        tint: NSColor = DevTypeTheme.accent,
        alpha: CGFloat = 0.05
    ) -> GlassCardView {
        let card = GlassCardView(tint: tint.withAlphaComponent(alpha))
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    static func makeHairline(axis: HairlineView.Axis = .horizontal) -> HairlineView {
        HairlineView(axis: axis)
    }

    /// Brand lockup: rounded logo with crimson ring + title/subtitle stack.
    static func makeBrandHeader(title: String, subtitle: String, logoSize: CGFloat = 40) -> NSView {
        let container = NSStackView()
        container.orientation = .horizontal
        container.alignment = .centerY
        container.spacing = 12
        container.translatesAutoresizingMaskIntoConstraints = false

        let logoImageView = ThemedImageView(
            border: { accent.withAlphaComponent(0.40) },
            borderWidth: 1,
            cornerRadius: logoSize * 0.24,
            masksToBounds: true
        )
        logoImageView.translatesAutoresizingMaskIntoConstraints = false
        logoImageView.imageScaling = .scaleProportionallyUpOrDown
        if let logo = load3DLogoImage(size: NSSize(width: logoSize, height: logoSize)) {
            logoImageView.image = logo
        }

        NSLayoutConstraint.activate([
            logoImageView.widthAnchor.constraint(equalToConstant: logoSize),
            logoImageView.heightAnchor.constraint(equalToConstant: logoSize)
        ])

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let titleLabel = makeLabel(title, style: .title3, weight: .bold, color: textPrimary)
        let subtitleLabel = makeLabel(subtitle, style: .caption2, weight: .medium, color: accentBright)
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        container.addArrangedSubview(logoImageView)
        container.addArrangedSubview(textStack)
        return container
    }
}

// MARK: - Appearance-reactive surface primitives

extension NSView {
    /// Resolves dynamic `NSColor` values against this view's `effectiveAppearance`
    /// so `CALayer` color assignments always track Light/Dark Mode accurately.
    func dtPerformWithEffectiveAppearance(_ body: () -> Void) {
        effectiveAppearance.performAsCurrentDrawingAppearance(body)
    }
}

/// Layer-backed `NSView` that re-resolves dynamic `NSColor` fills and borders
/// whenever `effectiveAppearance` or `ThemeEngine` snapshots change.
class ThemedSurfaceView: NSView, ThemeReactive {
    var backgroundColorProvider: (() -> NSColor?)? {
        didSet { applyThemeColors() }
    }
    var borderColorProvider: (() -> NSColor?)? {
        didSet { applyThemeColors() }
    }
    var borderWidthProvider: (() -> CGFloat)? {
        didSet { applyThemeColors() }
    }
    var onPerformKeyEquivalent: ((NSEvent) -> Bool)?
    var onDidMoveToWindow: ((NSWindow?) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onPerformKeyEquivalent?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onDidMoveToWindow?(window)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    convenience init(
        frame frameRect: NSRect = .zero,
        background: (() -> NSColor?)?,
        border: (() -> NSColor?)? = nil,
        borderWidth: CGFloat = 0,
        cornerRadius: CGFloat = 0,
        masksToBounds: Bool = false,
        observesDisplayOptions: Bool = true
    ) {
        self.init(frame: frameRect)
        self.backgroundColorProvider = background
        self.borderColorProvider = border
        self.borderWidthProvider = borderWidth > 0 ? {
            borderWidth * ThemeEngine.currentSnapshot.borderWidth
        } : nil
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = masksToBounds
        if observesDisplayOptions {
            startObservingDisplayOptions()
        }
        applyThemeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func startObservingDisplayOptions() {
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        applyThemeColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    func applyThemeColors() {
        dtPerformWithEffectiveAppearance {
            if let backgroundColorProvider {
                layer?.backgroundColor = backgroundColorProvider()?.cgColor
            }
            if let borderWidthProvider {
                layer?.borderWidth = borderWidthProvider()
            }
            if let borderColorProvider {
                layer?.borderColor = borderColorProvider()?.cgColor
            }
        }
    }
}

/// 1pt hairline divider that tracks both system appearance and Increase Contrast live.
final class HairlineView: ThemedSurfaceView {
    enum Axis {
        case horizontal
        case vertical
    }

    init(
        axis: Axis = .horizontal,
        color: @escaping () -> NSColor = { DevTypeTheme.hairline }
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColorProvider = { color() }
        startObservingDisplayOptions()
        switch axis {
        case .horizontal:
            heightAnchor.constraint(equalToConstant: 1).isActive = true
        case .vertical:
            widthAnchor.constraint(equalToConstant: 1).isActive = true
        }
        applyThemeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Layer-backed `NSImageView` that re-resolves dynamic `NSColor` borders/fills on appearance changes.
final class ThemedImageView: NSImageView, ThemeReactive {
    var backgroundColorProvider: (() -> NSColor?)? {
        didSet { applyThemeColors() }
    }
    var borderColorProvider: (() -> NSColor?)? {
        didSet { applyThemeColors() }
    }
    var borderWidthProvider: (() -> CGFloat)? {
        didSet { applyThemeColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    convenience init(
        background: (() -> NSColor?)? = nil,
        border: (() -> NSColor?)?,
        borderWidth: CGFloat = 1,
        cornerRadius: CGFloat = 0,
        masksToBounds: Bool = false,
        observesDisplayOptions: Bool = true
    ) {
        self.init(frame: .zero)
        self.backgroundColorProvider = background
        self.borderColorProvider = border
        self.borderWidthProvider = borderWidth > 0 ? {
            borderWidth * ThemeEngine.currentSnapshot.borderWidth
        } : nil
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = masksToBounds
        if borderWidth <= 0 {
            layer?.borderWidth = 0
        }
        if observesDisplayOptions {
            ThemeEngine.shared.register(self, applyImmediately: false)
        }
        applyThemeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        applyThemeColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    func applyThemeColors() {
        dtPerformWithEffectiveAppearance {
            if let backgroundColorProvider {
                layer?.backgroundColor = backgroundColorProvider()?.cgColor
            }
            if let borderWidthProvider {
                layer?.borderWidth = borderWidthProvider()
            }
            if let borderColorProvider {
                layer?.borderColor = borderColorProvider()?.cgColor
            }
        }
    }
}

/// Layer-backed `NSButton` that re-resolves dynamic `NSColor` fills/borders on appearance changes.
final class ThemedButton: NSButton, ThemeReactive {
    enum SizeConstraintMode {
        case exact
        case minimum
    }

    enum CornerRadiusBehavior {
        case fixed(CGFloat)
        case scaled(CGFloat)
        case capsule
    }

    private struct ThemedAttributedTitleSpec {
        let title: String
        let style: DevTypeTextStyle
        let weight: NSFont.Weight
        let family: DevTypeFontFamily
        let colorProvider: () -> NSColor
    }

    private struct ThemedSymbolSpec {
        let symbolName: String
        let basePointSize: CGFloat
        let weight: NSFont.Weight
        let tintProvider: () -> NSColor
    }

    private struct ScalableMetricsSpec {
        let baseWidth: CGFloat
        let baseHeight: CGFloat
        let mode: SizeConstraintMode
        let cornerRadius: CornerRadiusBehavior
    }

    private let focusRing = DevTypeFocusRing()
    private var themedAttributedTitle: ThemedAttributedTitleSpec?
    private var themedSymbol: ThemedSymbolSpec?
    private var scalableMetrics: ScalableMetricsSpec?
    private var scaledWidthConstraint: NSLayoutConstraint?
    private var scaledHeightConstraint: NSLayoutConstraint?
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var onFirstResponderChanged: ((Bool) -> Void)?
    private(set) var currentSymbolPointSizeForTesting: CGFloat?
    var scaledWidthConstraintForTesting: NSLayoutConstraint? { scaledWidthConstraint }
    var scaledHeightConstraintForTesting: NSLayoutConstraint? { scaledHeightConstraint }

    var backgroundColorProvider: (() -> NSColor?)? {
        didSet { applyThemeColors() }
    }
    var borderColorProvider: (() -> NSColor?)? {
        didSet { applyThemeColors() }
    }
    var borderWidthProvider: (() -> CGFloat)? {
        didSet { applyThemeColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        focusRingType = .none
    }

    convenience init(
        background: (() -> NSColor?)?,
        border: (() -> NSColor?)? = nil,
        borderWidth: CGFloat = 0,
        cornerRadius: CGFloat = 0,
        observesDisplayOptions: Bool = true
    ) {
        self.init(frame: .zero)
        self.backgroundColorProvider = background
        self.borderColorProvider = border
        self.borderWidthProvider = borderWidth > 0 ? {
            borderWidth * ThemeEngine.currentSnapshot.borderWidth
        } : nil
        layer?.cornerRadius = cornerRadius
        if borderWidth <= 0 {
            layer?.borderWidth = 0
        }
        if observesDisplayOptions {
            ThemeEngine.shared.register(self, applyImmediately: false)
        }
        applyThemeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Extra width on each side of the content. A borderless `NSButton` reports a width that fits
    /// its image and title exactly, which puts both against the edge of a filled capsule.
    var horizontalContentPadding: CGFloat = 0 {
        didSet { invalidateIntrinsicContentSize() }
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        if horizontalContentPadding > 0, size.width != NSView.noIntrinsicMetric {
            size.width += 2 * lastSnapshot.scaled(horizontalContentPadding)
        }
        return size
    }

    func setThemedAttributedTitle(
        _ title: String,
        style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system,
        color: @escaping () -> NSColor
    ) {
        themedAttributedTitle = ThemedAttributedTitleSpec(
            title: title,
            style: style,
            weight: weight,
            family: family,
            colorProvider: color
        )
        ThemeEngine.shared.register(self)
    }

    /// Binds an SF Symbol image whose point size scales with `ThemeSnapshot.textScale` and whose
    /// tint re-resolves on `ThemeEngine` and effective appearance updates.
    func setThemedSymbol(
        _ symbolName: String,
        basePointSize: CGFloat,
        weight: NSFont.Weight = .medium,
        tint: @escaping () -> NSColor
    ) {
        themedSymbol = ThemedSymbolSpec(
            symbolName: symbolName,
            basePointSize: basePointSize,
            weight: weight,
            tintProvider: tint
        )
        ThemeEngine.shared.register(self)
    }

    /// Binds width/height Auto Layout constraints and corner radius to scale automatically with
    /// `ThemeSnapshot.textScale` on `ThemeEngine` updates.
    func setScalableMetrics(
        baseWidth: CGFloat,
        baseHeight: CGFloat,
        mode: SizeConstraintMode = .exact,
        cornerRadius: CornerRadiusBehavior = .capsule
    ) {
        scaledWidthConstraint?.isActive = false
        scaledHeightConstraint?.isActive = false
        translatesAutoresizingMaskIntoConstraints = false

        let widthConstraint: NSLayoutConstraint
        let heightConstraint: NSLayoutConstraint
        switch mode {
        case .exact:
            widthConstraint = widthAnchor.constraint(equalToConstant: baseWidth)
            heightConstraint = heightAnchor.constraint(equalToConstant: baseHeight)
        case .minimum:
            widthConstraint = widthAnchor.constraint(greaterThanOrEqualToConstant: baseWidth)
            heightConstraint = heightAnchor.constraint(greaterThanOrEqualToConstant: baseHeight)
        }
        widthConstraint.isActive = true
        heightConstraint.isActive = true
        scaledWidthConstraint = widthConstraint
        scaledHeightConstraint = heightConstraint
        scalableMetrics = ScalableMetricsSpec(
            baseWidth: baseWidth,
            baseHeight: baseHeight,
            mode: mode,
            cornerRadius: cornerRadius
        )
        ThemeEngine.shared.register(self)
    }

    /// Convenience binder that configures both scalable frame metrics and a reactive SF Symbol
    /// image so `ThemeEngine` updates automatically resize constraints, corner radius, symbol
    /// point size, and tint.
    func configureScalableSymbol(
        baseWidth: CGFloat,
        baseHeight: CGFloat,
        sizeMode: SizeConstraintMode = .exact,
        cornerRadius: CornerRadiusBehavior = .capsule,
        symbol: String,
        baseSymbolPointSize: CGFloat,
        weight: NSFont.Weight = .medium,
        tint: @escaping () -> NSColor
    ) {
        themedSymbol = ThemedSymbolSpec(
            symbolName: symbol,
            basePointSize: baseSymbolPointSize,
            weight: weight,
            tintProvider: tint
        )
        setScalableMetrics(
            baseWidth: baseWidth,
            baseHeight: baseHeight,
            mode: sizeMode,
            cornerRadius: cornerRadius
        )
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        applyThemeColors()
        refreshScalableMetrics(using: snapshot)
        refreshThemedSymbol(using: snapshot)
        refreshThemedAttributedTitle(using: snapshot)
    }

    private func refreshScalableMetrics(using snapshot: ThemeSnapshot) {
        guard let spec = scalableMetrics else { return }
        let scaledWidth = snapshot.scaled(spec.baseWidth)
        let scaledHeight = snapshot.scaled(spec.baseHeight)
        scaledWidthConstraint?.constant = scaledWidth
        scaledHeightConstraint?.constant = scaledHeight
        switch spec.cornerRadius {
        case .fixed(let radius):
            layer?.cornerRadius = radius
        case .scaled(let baseRadius):
            layer?.cornerRadius = snapshot.scaled(baseRadius)
        case .capsule:
            layer?.cornerRadius = scaledHeight / 2
        }
        invalidateIntrinsicContentSize()
    }

    private func refreshThemedSymbol(using snapshot: ThemeSnapshot) {
        guard let spec = themedSymbol else { return }
        let scaledPointSize = (spec.basePointSize * snapshot.textScale * 2).rounded() / 2
        currentSymbolPointSizeForTesting = scaledPointSize
        dtPerformWithEffectiveAppearance {
            let tint = spec.tintProvider()
            contentTintColor = tint
            image = DevTypeTheme.tintedSymbol(
                spec.symbolName,
                size: scaledPointSize,
                weight: spec.weight,
                color: tint
            ) ?? NSImage()
        }
    }

    private func refreshThemedAttributedTitle(using snapshot: ThemeSnapshot) {
        guard let spec = themedAttributedTitle else { return }
        attributedTitle = NSAttributedString(
            string: spec.title,
            attributes: [
                .font: snapshot.font(for: spec.style, weight: spec.weight, family: spec.family),
                .foregroundColor: spec.colorProvider()
            ]
        )
        invalidateIntrinsicContentSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
        refreshThemedSymbol(using: lastSnapshot)
        refreshThemedAttributedTitle(using: lastSnapshot)
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
            onFirstResponderChanged?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
            onFirstResponderChanged?(false)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: layer?.cornerRadius ?? 0, policy: focusRing)
    }

    func applyThemeColors() {
        dtPerformWithEffectiveAppearance {
            if let backgroundColorProvider {
                layer?.backgroundColor = backgroundColorProvider()?.cgColor
            }
            if let borderWidthProvider {
                layer?.borderWidth = borderWidthProvider()
            }
            if let borderColorProvider {
                layer?.borderColor = borderColorProvider()?.cgColor
            }
        }
    }
}

/// Layer-backed `NSScrollView` that re-resolves dynamic `NSColor` borders/fills on appearance changes.
final class ThemedScrollView: NSScrollView, ThemeReactive {
    var borderColorProvider: (() -> NSColor?)? {
        didSet { applyThemeColors() }
    }
    var borderWidthProvider: (() -> CGFloat)? {
        didSet { applyThemeColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    convenience init(
        border: (() -> NSColor?)?,
        borderWidth: CGFloat = 1,
        cornerRadius: CGFloat = 0,
        observesDisplayOptions: Bool = true
    ) {
        self.init(frame: .zero)
        self.borderColorProvider = border
        self.borderWidthProvider = borderWidth > 0 ? {
            borderWidth * ThemeEngine.currentSnapshot.borderWidth
        } : nil
        layer?.cornerRadius = cornerRadius
        if borderWidth <= 0 {
            layer?.borderWidth = 0
        }
        if observesDisplayOptions {
            ThemeEngine.shared.register(self, applyImmediately: false)
        }
        applyThemeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        applyThemeColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    func applyThemeColors() {
        dtPerformWithEffectiveAppearance {
            if let borderWidthProvider {
                layer?.borderWidth = borderWidthProvider()
            }
            if let borderColorProvider {
                layer?.borderColor = borderColorProvider()?.cgColor
            }
        }
    }
}

// MARK: - Glass container (Liquid Glass on macOS 26+, material fallback below)

/// A rounded glass surface. Add content to `contentView`.
final class GlassContainerView: NSView, ThemeReactive {
    let contentView = NSView()
    private var surfaceCoordinator: PanelSurfaceCoordinator?

    init(
        cornerRadius: CGFloat = DevTypeTheme.Radius.panel,
        tint: NSColor = DevTypeTheme.accent.withAlphaComponent(0.10),
        material: NSVisualEffectView.Material = .popover,
        blending: NSVisualEffectView.BlendingMode = .behindWindow,
        showsBorder: Bool = true
    ) {
        super.init(frame: .zero)
        surfaceCoordinator = PanelSurfaceCoordinator(
            host: self,
            contentView: contentView,
            configuration: PanelSurfaceCoordinator.Configuration(
                cornerRadius: .fixed(cornerRadius),
                material: material,
                blendingMode: blending,
                prefersLiquidGlass: true,
                glassTintProvider: { tint },
                translucentOverlayProvider: { tint },
                borderColorProvider: { snapshot, mode in
                    guard showsBorder else { return nil }
                    switch mode {
                    case .opaqueFallback: return DevTypeTheme.accent.withAlphaComponent(snapshot.increaseContrast ? 0.65 : 0.45)
                    case .liquidGlass: return snapshot.increaseContrast ? DevTypeTheme.accent.withAlphaComponent(0.55) : nil
                    case .visualEffect: return DevTypeTheme.accent.withAlphaComponent(snapshot.increaseContrast ? 0.48 : 0.26)
                    }
                }
            )
        )
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        surfaceCoordinator?.hostDidChangeEffectiveAppearance()
    }

    override func layout() {
        super.layout()
        surfaceCoordinator?.hostDidLayout()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) { surfaceCoordinator?.applyTheme(snapshot) }
}

/// Rounded card used inside windows: frosted material + tint + hairline.
/// Fully constraint-driven so the card stretches correctly in Auto Layout chains.
final class GlassCardView: NSView, ThemeReactive {
    let contentView = NSView()

    private let tint: NSColor
    private var visualEffectView: NSVisualEffectView?
    private var tintView: NSView?
    private var lastSnapshot: ThemeSnapshot

    init(
        cornerRadius: CGFloat = DevTypeTheme.Radius.card,
        tint: NSColor = DevTypeTheme.accent.withAlphaComponent(0.07)
    ) {
        self.tint = tint
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true

        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentView.topAnchor.constraint(equalTo: topAnchor),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        syncBackdropSurface(for: lastSnapshot)
        applyAppearance(for: lastSnapshot)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(for: lastSnapshot)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        syncBackdropSurface(for: snapshot)
        applyAppearance(for: snapshot)
    }

    private func syncBackdropSurface(for snapshot: ThemeSnapshot) {
        if snapshot.reduceTransparency {
            visualEffectView?.removeFromSuperview()
            visualEffectView = nil
            tintView?.removeFromSuperview()
            tintView = nil
            return
        }

        if visualEffectView == nil {
            let effect = NSVisualEffectView()
            effect.material = .contentBackground
            effect.blendingMode = .withinWindow
            effect.state = .active
            effect.translatesAutoresizingMaskIntoConstraints = false
            addSubview(effect, positioned: .below, relativeTo: contentView)

            let tintLayerView = NSView()
            tintLayerView.wantsLayer = true
            tintLayerView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(tintLayerView, positioned: .below, relativeTo: contentView)

            for view in [effect, tintLayerView] {
                NSLayoutConstraint.activate([
                    view.leadingAnchor.constraint(equalTo: leadingAnchor),
                    view.trailingAnchor.constraint(equalTo: trailingAnchor),
                    view.topAnchor.constraint(equalTo: topAnchor),
                    view.bottomAnchor.constraint(equalTo: bottomAnchor)
                ])
            }
            visualEffectView = effect
            tintView = tintLayerView
        }
    }

    private func applyAppearance(for snapshot: ThemeSnapshot) {
        dtPerformWithEffectiveAppearance {
            layer?.borderWidth = snapshot.borderWidth
            layer?.borderColor = DevTypeTheme.hairline.cgColor
            if snapshot.reduceTransparency {
                layer?.backgroundColor = DevTypeTheme.cardBackgroundSolid.cgColor
            } else {
                layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor
                tintView?.layer?.backgroundColor = tint.cgColor
            }
        }
    }
}

// MARK: - Shared focus ring primitive

extension DevTypeTheme {
    /// The app's one focus-ring primitive: draws a consistent, `increaseContrast`-aware ring
    /// inside `bounds` when `view` should show focus.
    ///
    /// Every control evaluates focus visibility through a `DevTypeFocusRing` policy (key window,
    /// Full Keyboard Access, and a text field's field editor). Omitting `policy` resolves the
    /// view's lazily associated `DevTypeFocusRing` via `NSView.dtFocusRing()`, so no control can
    /// fall back to an unchecked `firstResponder` check while painting always stays centralized
    /// here with one stroke, one geometry, and one colour.
    /// A `nil` `cornerRadius` draws a full capsule.
    static func drawFocusRing(
        for view: NSView,
        in bounds: NSRect? = nil,
        cornerRadius: CGFloat?,
        policy: DevTypeFocusRing? = nil
    ) {
        let resolvedPolicy = policy ?? view.dtFocusRing()
        guard resolvedPolicy.shouldDraw(for: view) else { return }
        drawFocusRingPath(in: bounds ?? view.bounds, cornerRadius: cornerRadius)
    }

    /// Strokes the shared ring, inset by half its width so every pixel stays inside `bounds`.
    static func drawFocusRingPath(in bounds: NSRect, cornerRadius: CGFloat?) {
        let width = DevTypeFocusRing.lineWidth()
        let ringRect = DevTypeFocusRing.ringRect(for: bounds, lineWidth: width)
        guard ringRect.width > 0, ringRect.height > 0 else { return }
        let maxRadius = min(ringRect.width, ringRect.height) / 2
        let radius = min(max(0, cornerRadius ?? maxRadius), maxRadius)
        let ring = NSBezierPath(roundedRect: ringRect, xRadius: radius, yRadius: radius)
        ring.lineWidth = width
        DevTypeFocusRing.strokeColor().setStroke()
        ring.stroke()
    }
}

// MARK: - Capsule button

/// Fully rounded push button drawn in the Crimson Glass language.
/// Stays non-final so `AccessibleDisclosureButton` can specialize it while keeping
/// `CapsuleButton` API backward-compatible for non-radio push buttons.
class CapsuleButton: NSButton, ThemeReactive, AccessibleRadioChoiceControl {
    enum Style {
        case primary      // crimson gradient, white text
        case secondary    // frosted outline
        case destructive  // crimson tinted outline
    }

    var buttonStyle: Style = .secondary {
        didSet {
            rebuildSymbols(for: lastSnapshot)
            font = lastSnapshot.font(for: .body, weight: buttonStyle == .primary ? .semibold : .medium)
            needsDisplay = true
        }
    }
    private var hovering = false { didSet { needsDisplay = true } }
    private var symbolName: String?
    private var trailingSymbolName: String?
    private var symbolImage: NSImage?
    private var trailingSymbolImage: NSImage?
    private var lastSnapshot: ThemeSnapshot

    /// Optional keyboard shortcut hint rendered separately from `title` so VoiceOver reads
    /// `title` cleanly as the button label and exposes the shortcut via `accessibilityHelp`.
    var shortcutHint: String? {
        didSet {
            updateShortcutAccessibilityHelp()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    /// Optional provider that derives the button's VoiceOver label from its `title`.
    /// When set, updating `title` recomputes the accessibility label via this closure
    /// instead of overwriting custom capability context with the bare button title.
    var accessibilityLabelProvider: ((String) -> String)? {
        didSet {
            updateAccessibilityLabel()
        }
    }

    override var title: String {
        didSet {
            // §5.1: keep the AX label bound to the provider (if any) or the clean title.
            updateAccessibilityLabel()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    // `dynamic` so Swift call sites go through the Objective-C setter that KVO wraps; without it
    // observers (WindowFocusManager's key-view-loop rebuilds) never hear the change.
    override dynamic var isEnabled: Bool {
        didSet { needsDisplay = true }
    }

    var style: Style {
        get { buttonStyle }
        set { buttonStyle = newValue; needsDisplay = true }
    }

    init(
        title: String,
        shortcutHint: String? = nil,
        symbol: String? = nil,
        trailingSymbol: String? = nil,
        style: Style = .secondary,
        target: AnyObject? = nil,
        action: Selector? = nil
    ) {
        self.shortcutHint = shortcutHint
        self.symbolName = symbol
        self.trailingSymbolName = trailingSymbol
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        self.buttonStyle = style
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        // §5.1: `CapsuleButton` draws its own title, so AppKit has no text to
        // report. Without an explicit label VoiceOver announces "button" only.
        setAccessibilityRole(NSAccessibility.Role.button)
        updateAccessibilityLabel()
        updateShortcutAccessibilityHelp()

        setContentHuggingPriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        ThemeEngine.shared.register(self)
    }

    private func updateAccessibilityLabel() {
        setAccessibilityLabel(accessibilityLabelProvider?(title) ?? title)
    }

    private func updateShortcutAccessibilityHelp() {
        if let shortcutHint, !shortcutHint.isEmpty {
            setAccessibilityHelp(shortcutHint)
        } else {
            setAccessibilityHelp(nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: .body, weight: buttonStyle == .primary ? .semibold : .medium)
        rebuildSymbols(for: snapshot)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private func rebuildSymbols(for snapshot: ThemeSnapshot) {
        let primarySize = snapshot.scaled(12)
        let trailingSize = snapshot.scaled(11)
        symbolImage = symbolName.flatMap {
            DevTypeTheme.tintedSymbol(
                $0,
                size: primarySize,
                weight: .semibold,
                color: buttonStyle == .primary ? .white : (buttonStyle == .destructive ? DevTypeTheme.accentBright : DevTypeTheme.textPrimary)
            )
        }
        trailingSymbolImage = trailingSymbolName.flatMap {
            DevTypeTheme.tintedSymbol(
                $0,
                size: trailingSize,
                weight: .medium,
                color: buttonStyle == .primary ? .white : DevTypeTheme.textSecondary
            )
        }
    }

    var symbol: String? {
        get { symbolName }
        set { setSymbol(newValue) }
    }

    func setSymbol(_ name: String?) {
        symbolName = name
        rebuildSymbols(for: lastSnapshot)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let resolvedFont = font ?? lastSnapshot.font(for: .body, weight: .medium)
        let textSize = (title as NSString).size(withAttributes: [
            .font: resolvedFont
        ])
        var width = textSize.width + lastSnapshot.scaled(30)
        if let shortcutHint, !shortcutHint.isEmpty {
            let shortcutFont = lastSnapshot.font(for: .caption2, weight: .medium)
            let shortcutSize = (shortcutHint as NSString).size(withAttributes: [
                .font: shortcutFont
            ])
            width += lastSnapshot.scaled(6) + shortcutSize.width
        }
        if symbolImage != nil { width += lastSnapshot.scaled(18) }
        if trailingSymbolImage != nil { width += lastSnapshot.scaled(16) }
        let height = max(lastSnapshot.controlHeight, ceil(textSize.height) + 10)
        return NSSize(width: max(lastSnapshot.scaled(44), ceil(width)), height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        let highContrast = lastSnapshot.increaseContrast
        let borderWidth = buttonStyle == .primary ? lastSnapshot.strongBorderWidth : lastSnapshot.borderWidth
        let inset = borderWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let highlighted = cell?.isHighlighted == true && isEnabled

        NSGraphicsContext.saveGraphicsState()
        switch buttonStyle {
        case .primary:
            if isEnabled {
                let shadow = NSShadow()
                shadow.shadowColor = DevTypeTheme.accent.withAlphaComponent(0.45)
                shadow.shadowBlurRadius = 7
                shadow.shadowOffset = NSSize(width: 0, height: -1)
                shadow.set()
                let gradient = NSGradient(colors: [DevTypeTheme.accentBright, DevTypeTheme.accentDeep])
                gradient?.draw(in: path, angle: 90)
                NSGraphicsContext.restoreGraphicsState()
                NSGraphicsContext.saveGraphicsState()
                let strokeColor = highContrast
                    ? NSColor.white.withAlphaComponent(0.92)
                    : DevTypeTheme.accentBright.withAlphaComponent(0.55)
                strokeColor.setStroke()
                path.lineWidth = borderWidth
                path.stroke()
            } else {
                DevTypeTheme.accent.withAlphaComponent(0.30).setFill()
                path.fill()
            }
        case .secondary:
            // §5.3: white overlays were invisible under a light appearance.
            DevTypeTheme.contrastOverlay(hovering ? (highContrast ? 0.16 : 0.11) : (highContrast ? 0.10 : 0.065)).setFill()
            path.fill()
            DevTypeTheme.contrastOverlay(hovering ? (highContrast ? 0.56 : 0.28) : (highContrast ? 0.44 : 0.20)).setStroke()
            path.lineWidth = borderWidth
            path.stroke()
        case .destructive:
            DevTypeTheme.accent.withAlphaComponent(hovering ? (highContrast ? 0.24 : 0.16) : (highContrast ? 0.16 : 0.09)).setFill()
            path.fill()
            DevTypeTheme.accent.withAlphaComponent(hovering ? (highContrast ? 0.88 : 0.55) : (highContrast ? 0.72 : 0.38)).setStroke()
            path.lineWidth = lastSnapshot.differentiateWithoutColor ? max(borderWidth, 1.5) : borderWidth
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()

        if highlighted {
            NSColor.black.withAlphaComponent(0.18).setFill()
            path.fill()
        }

        // Keyboard focus ring.
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: radius)

        // Title + optional symbol, centered as a group.
        let alpha: CGFloat = isEnabled ? 1.0 : 0.45
        let textColor: NSColor
        switch buttonStyle {
        case .primary: textColor = .white
        case .secondary: textColor = DevTypeTheme.textPrimary
        case .destructive: textColor = DevTypeTheme.accentBright
        }
        let resolvedFont = font ?? lastSnapshot.font(for: .body, weight: .medium)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: resolvedFont,
            .foregroundColor: textColor.withAlphaComponent(alpha)
        ]
        if buttonStyle == .destructive && lastSnapshot.differentiateWithoutColor && symbolImage == nil {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        let textSize = (title as NSString).size(withAttributes: attributes)
        let activeShortcut = shortcutHint.flatMap { $0.isEmpty ? nil : $0 }
        let shortcutFont = lastSnapshot.font(for: .caption2, weight: .medium)
        let shortcutAttributes: [NSAttributedString.Key: Any] = [
            .font: shortcutFont,
            .foregroundColor: textColor.withAlphaComponent(alpha * 0.72)
        ]
        let shortcutSize = activeShortcut.map { ($0 as NSString).size(withAttributes: shortcutAttributes) } ?? .zero
        let shortcutSpacing: CGFloat = activeShortcut == nil ? 0 : lastSnapshot.scaled(6)
        let imageSize = symbolImage?.size ?? .zero
        let trailingSize = trailingSymbolImage?.size ?? .zero
        let spacing: CGFloat = symbolImage == nil ? 0 : 6
        let trailingSpacing: CGFloat = trailingSymbolImage == nil ? 0 : 5
        let combined = textSize.width
            + (symbolImage == nil ? 0 : imageSize.width + spacing)
            + (activeShortcut == nil ? 0 : shortcutSize.width + shortcutSpacing)
            + (trailingSymbolImage == nil ? 0 : trailingSize.width + trailingSpacing)
        var x = (bounds.width - combined) / 2
        let y = (bounds.height - textSize.height) / 2

        if let symbolImage {
            let imageRect = NSRect(
                x: x,
                y: (bounds.height - imageSize.height) / 2,
                width: imageSize.width,
                height: imageSize.height
            )
            // `NSButton.isFlipped` is true, so this draws into a flipped context. The short
            // `draw(in:from:operation:fraction:)` form ignores that and renders the glyph
            // upside down (trash lid at the bottom, import/export arrows reversed) — the
            // `respectFlipped:` overload is the only one that compensates.
            symbolImage.draw(
                in: imageRect,
                from: .zero,
                operation: .sourceOver,
                fraction: alpha,
                respectFlipped: true,
                hints: nil
            )
            x += imageSize.width + spacing
        }
        (title as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
        x += textSize.width
        if let activeShortcut {
            x += shortcutSpacing
            let shortcutY = (bounds.height - shortcutSize.height) / 2
            (activeShortcut as NSString).draw(
                at: NSPoint(x: x, y: shortcutY),
                withAttributes: shortcutAttributes
            )
            x += shortcutSize.width
        }
        if let trailingSymbolImage {
            x += trailingSpacing
            let trailingRect = NSRect(
                x: x,
                y: (bounds.height - trailingSize.height) / 2,
                width: trailingSize.width,
                height: trailingSize.height
            )
            trailingSymbolImage.draw(
                in: trailingRect,
                from: .zero,
                operation: .sourceOver,
                fraction: alpha,
                respectFlipped: true,
                hints: nil
            )
        }
    }
}

// MARK: - Icon-only capsule

/// Circular, icon-only sibling of `CapsuleButton.secondary`: same frosted fill,
/// hover, highlight, and focus ring, minus the title. For header affordances that
/// have no horizontal room for a label — the glyph plus a tooltip carries them.
final class GlassIconButton: NSButton, ThemeReactive {
    private var hovering = false { didSet { needsDisplay = true } }
    private var isActive = false { didSet { needsDisplay = true } }
    private var symbolName: String
    private var symbolTint: NSColor
    private var symbolImage: NSImage?
    private var statusBadgeTint: NSColor?
    private let baseDiameter: CGFloat
    private var lastSnapshot: ThemeSnapshot

    /// Whether the button is currently rendering a non-color status badge indicator.
    var hasStatusBadge: Bool { statusBadgeTint != nil }

    // `dynamic` so Swift call sites go through the Objective-C setter that KVO wraps; without it
    // observers (WindowFocusManager's key-view-loop rebuilds) never hear the change.
    override dynamic var isEnabled: Bool {
        didSet { needsDisplay = true }
    }

    init(
        symbol: String,
        accessibilityLabel: String,
        diameter: CGFloat = 26,
        target: AnyObject?,
        action: Selector?
    ) {
        self.baseDiameter = diameter
        self.symbolName = symbol
        self.symbolTint = DevTypeTheme.textPrimary
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        title = ""
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        // §5.1: nothing here is a title AppKit can report, so the label is explicit.
        setAccessibilityRole(NSAccessibility.Role.button)
        setAccessibilityLabel(accessibilityLabel)

        setContentHuggingPriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        rebuildSymbol(for: snapshot)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private func rebuildSymbol(for snapshot: ThemeSnapshot) {
        let effectiveDiameter = snapshot.scaled(baseDiameter)
        symbolImage = DevTypeTheme.tintedSymbol(
            symbolName,
            size: effectiveDiameter * 0.5,
            weight: .semibold,
            color: symbolTint
        )
    }

    func update(
        symbol: String,
        tint: NSColor = DevTypeTheme.textPrimary,
        active: Bool = false,
        statusBadgeTint: NSColor? = nil,
        accessibilityLabel: String? = nil
    ) {
        self.symbolName = symbol
        self.symbolTint = tint
        self.isActive = active
        self.statusBadgeTint = statusBadgeTint
        rebuildSymbol(for: lastSnapshot)
        if let accessibilityLabel {
            setAccessibilityLabel(accessibilityLabel)
        }
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let effectiveDiameter = lastSnapshot.scaled(baseDiameter)
        return NSSize(width: effectiveDiameter, height: effectiveDiameter)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        let highContrast = lastSnapshot.increaseContrast
        let borderWidth = isActive ? lastSnapshot.strongBorderWidth : lastSnapshot.borderWidth
        let inset = borderWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        if isActive {
            DevTypeTheme.accent.withAlphaComponent(hovering ? (highContrast ? 0.30 : 0.24) : (highContrast ? 0.22 : 0.16)).setFill()
            path.fill()
            DevTypeTheme.accent.withAlphaComponent(hovering ? (highContrast ? 0.90 : 0.65) : (highContrast ? 0.78 : 0.45)).setStroke()
            path.lineWidth = borderWidth
            path.stroke()
            if lastSnapshot.differentiateWithoutColor {
                let innerRing = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 2.5, dy: 2.5),
                    xRadius: max(0, radius - 2.5),
                    yRadius: max(0, radius - 2.5)
                )
                DevTypeTheme.textPrimary.withAlphaComponent(0.75).setStroke()
                innerRing.lineWidth = 1
                innerRing.stroke()
            }
        } else {
            // §5.3: contrast overlays rather than white ones, so the frosted fill
            // survives a light appearance.
            DevTypeTheme.contrastOverlay(hovering ? (highContrast ? 0.16 : 0.11) : (highContrast ? 0.10 : 0.065)).setFill()
            path.fill()
            DevTypeTheme.contrastOverlay(hovering ? (highContrast ? 0.56 : 0.28) : (highContrast ? 0.44 : 0.20)).setStroke()
            path.lineWidth = borderWidth
            path.stroke()
        }

        if cell?.isHighlighted == true && isEnabled {
            NSColor.black.withAlphaComponent(0.18).setFill()
            path.fill()
        }

        DevTypeTheme.drawFocusRing(for: self, cornerRadius: radius)

        guard let symbolImage else { return }
        let imageSize = symbolImage.size
        let imageRect = NSRect(
            x: (bounds.width - imageSize.width) / 2,
            y: (bounds.height - imageSize.height) / 2,
            width: imageSize.width,
            height: imageSize.height
        )
        // `NSButton.isFlipped` is true — only the `respectFlipped:` overload
        // compensates, otherwise the glyph renders upside down.
        symbolImage.draw(
            in: imageRect,
            from: .zero,
            operation: .sourceOver,
            fraction: isEnabled ? 1.0 : 0.45,
            respectFlipped: true,
            hints: nil
        )

        if let badgeTint = statusBadgeTint {
            let badgeDiameter = min(max(6, lastSnapshot.scaled(6.5)), bounds.width * 0.34)
            let badgeInset: CGFloat = 2
            let badgeRect = NSRect(
                x: bounds.maxX - badgeDiameter - badgeInset,
                y: badgeInset,
                width: badgeDiameter,
                height: badgeDiameter
            )
            let badgePath = NSBezierPath(ovalIn: badgeRect)
            badgeTint.setFill()
            badgePath.fill()

            let ringColor = (highContrast || lastSnapshot.differentiateWithoutColor)
                ? DevTypeTheme.textPrimary
                : NSColor.windowBackgroundColor
            ringColor.setStroke()
            badgePath.lineWidth = highContrast ? 1.5 : 1.0
            badgePath.stroke()
        }
    }
}

// MARK: - Split capsule (primary + disclosure)

/// Primary capsule with a trailing chevron segment composed from two native
/// `NSButton` controls inside one visual pill group. Main click runs `primaryAction`;
/// the trailing chevron segment runs `disclosureAction` (e.g. "Add from Template").
final class SplitCapsuleButton: NSView, ThemeReactive {
    private let primaryTitle: String
    private let symbolName: String?
    private var lastSnapshot: ThemeSnapshot
    private var disclosureWidthConstraint: NSLayoutConstraint?

    private var disclosureWidth: CGFloat {
        lastSnapshot.scaled(22)
    }

    let primaryButton: NSButton
    let disclosureButton: NSButton

    init(
        title: String,
        symbol: String? = "plus",
        disclosureTooltip: String,
        target: AnyObject?,
        primaryAction: Selector,
        disclosureAction: Selector
    ) {
        self.primaryTitle = title
        self.symbolName = symbol
        self.lastSnapshot = ThemeEngine.shared.snapshot
        let primarySegment = SplitCapsuleSegmentButton(
            segment: .primary(title: title, symbolName: symbol),
            accessibilityLabel: title,
            tooltip: nil,
            target: target,
            action: primaryAction
        )
        let disclosureSegment = SplitCapsuleSegmentButton(
            segment: .disclosure,
            accessibilityLabel: disclosureTooltip,
            tooltip: disclosureTooltip,
            target: target,
            action: disclosureAction
        )
        self.primaryButton = primarySegment
        self.disclosureButton = disclosureSegment

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        setContentHuggingPriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        dtSetAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)

        addSubview(primarySegment)
        addSubview(disclosureSegment)

        let disclosureWidthConstraint = disclosureSegment.widthAnchor.constraint(equalToConstant: disclosureWidth)
        self.disclosureWidthConstraint = disclosureWidthConstraint
        NSLayoutConstraint.activate([
            primarySegment.leadingAnchor.constraint(equalTo: leadingAnchor),
            primarySegment.topAnchor.constraint(equalTo: topAnchor),
            primarySegment.bottomAnchor.constraint(equalTo: bottomAnchor),
            primarySegment.trailingAnchor.constraint(equalTo: disclosureSegment.leadingAnchor),

            disclosureSegment.trailingAnchor.constraint(equalTo: trailingAnchor),
            disclosureSegment.topAnchor.constraint(equalTo: topAnchor),
            disclosureSegment.bottomAnchor.constraint(equalTo: bottomAnchor),
            disclosureWidthConstraint
        ])

        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        disclosureWidthConstraint?.constant = disclosureWidth
        invalidateIntrinsicContentSize()
        needsDisplay = true
        primaryButton.needsDisplay = true
        disclosureButton.needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let textSize = (primaryTitle as NSString).size(withAttributes: [
            .font: lastSnapshot.font(for: .body, weight: .semibold)
        ])
        var width = textSize.width + lastSnapshot.scaled(30) + disclosureWidth
        if symbolName != nil { width += lastSnapshot.scaled(18) }
        let height = max(lastSnapshot.controlHeight, ceil(textSize.height) + 10)
        return NSSize(width: max(lastSnapshot.scaled(66), ceil(width)), height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let highContrast = lastSnapshot.increaseContrast
        let borderWidth = lastSnapshot.strongBorderWidth
        let inset = borderWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = DevTypeTheme.accent.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 7
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        let gradient = NSGradient(colors: [DevTypeTheme.accentBright, DevTypeTheme.accentDeep])
        gradient?.draw(in: path, angle: 90)
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        let strokeColor = highContrast
            ? NSColor.white.withAlphaComponent(0.92)
            : DevTypeTheme.accentBright.withAlphaComponent(0.55)
        strokeColor.setStroke()
        path.lineWidth = borderWidth
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()

        let splitX = bounds.maxX - disclosureWidth
        let dividerColor = highContrast
            ? NSColor.white.withAlphaComponent(0.85)
            : DevTypeTheme.accentDeep.withAlphaComponent(0.35)
        dividerColor.setStroke()
        let divider = NSBezierPath()
        divider.move(to: NSPoint(x: splitX, y: rect.minY + 5))
        divider.line(to: NSPoint(x: splitX, y: rect.maxY - 5))
        divider.lineWidth = highContrast ? 1.5 : 1
        divider.stroke()
    }
}

private final class SplitCapsuleSegmentButton: NSButton {
    enum Segment {
        case primary(title: String, symbolName: String?)
        case disclosure
    }

    private let segment: Segment
    private var hovering = false { didSet { needsDisplay = true } }

    init(
        segment: Segment,
        accessibilityLabel: String,
        tooltip: String?,
        target: AnyObject?,
        action: Selector
    ) {
        self.segment = segment
        super.init(frame: .zero)
        switch segment {
        case .primary(let title, _):
            self.title = title
        case .disclosure:
            self.title = ""
        }
        self.target = target
        self.action = action
        self.toolTip = tooltip
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
        if let tooltip {
            setAccessibilityHelp(tooltip)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = max(0, (bounds.height - 1) / 2)
        let highlighted = cell?.isHighlighted == true && isEnabled

        if hovering || highlighted {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: bounds).addClip()
            let extendedRect: NSRect
            switch segment {
            case .primary:
                extendedRect = NSRect(x: 0.5, y: 0.5, width: bounds.width + radius, height: bounds.height - 1)
            case .disclosure:
                extendedRect = NSRect(x: -radius, y: 0.5, width: bounds.width + radius - 0.5, height: bounds.height - 1)
            }
            let overlay = NSBezierPath(roundedRect: extendedRect, xRadius: radius, yRadius: radius)
            NSColor.black.withAlphaComponent(highlighted ? 0.18 : 0.08).setFill()
            overlay.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        DevTypeTheme.drawFocusRing(for: self, cornerRadius: radius)

        switch segment {
        case .primary(let primaryTitle, let symbolName):
            let snapshot = ThemeEngine.currentSnapshot
            let symbolImage = symbolName.flatMap {
                DevTypeTheme.tintedSymbol($0, size: snapshot.scaled(12), weight: .semibold, color: .white)
            }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: DevTypeTheme.font(.body, .semibold),
                .foregroundColor: NSColor.white
            ]
            let textSize = (primaryTitle as NSString).size(withAttributes: attributes)
            let imageSize = symbolImage?.size ?? .zero
            let spacing: CGFloat = symbolImage == nil ? 0 : 6
            let combined = textSize.width + (symbolImage == nil ? 0 : imageSize.width + spacing)
            var x = (bounds.width - combined) / 2
            let y = (bounds.height - textSize.height) / 2

            if let symbolImage {
                let imageRect = NSRect(
                    x: x,
                    y: (bounds.height - imageSize.height) / 2,
                    width: imageSize.width,
                    height: imageSize.height
                )
                symbolImage.draw(
                    in: imageRect,
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1,
                    respectFlipped: true,
                    hints: nil
                )
                x += imageSize.width + spacing
            }
            (primaryTitle as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attributes)

        case .disclosure:
            let chevronSize = ThemeEngine.currentSnapshot.scaled(9)
            if let chevron = DevTypeTheme.tintedSymbol("chevron.down", size: chevronSize, weight: .bold, color: .white) {
                let cx = (bounds.width - chevron.size.width) / 2
                let cy = (bounds.height - chevron.size.height) / 2
                chevron.draw(
                    in: NSRect(x: cx, y: cy, width: chevron.size.width, height: chevron.size.height),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1,
                    respectFlipped: true,
                    hints: nil
                )
            }
        }
    }
}

// MARK: - Pill badge

/// Small rounded badge: tinted fill + optional status dot (or non-color glyph) + label.
final class PillBadgeView: NSView, ThemeReactive {
    private let label: NSTextField
    private let dot = NSView()
    private let statusIconView = NSImageView()
    private var tint: NSColor
    private let showsDot: Bool
    private let textStyle: DevTypeTextStyle
    private let fontWeight: NSFont.Weight
    private let fontFamily: DevTypeFontFamily
    private var statusSymbolName: String?
    private var lastSnapshot: ThemeSnapshot

    /// Upper bound on the pill's width. A long trigger keyword truncates inside
    /// the badge instead of shoving the row's title and preview off-screen.
    var maximumWidth: CGFloat? {
        didSet {
            maxWidthConstraint?.isActive = false
            maxWidthConstraint = nil
            guard let maximumWidth else { return }
            // Truncation has to be on, otherwise the capped label just clips.
            label.lineBreakMode = .byTruncatingTail
            let constraint = widthAnchor.constraint(lessThanOrEqualToConstant: maximumWidth)
            constraint.isActive = true
            maxWidthConstraint = constraint
        }
    }

    private var maxWidthConstraint: NSLayoutConstraint?

    /// Current text displayed inside the pill badge.
    var text: String {
        label.stringValue
    }

    /// True when the non-color status icon is currently shown in place of the color-only dot.
    var isShowingNonColorGlyph: Bool {
        showsDot && !statusIconView.isHidden
    }

    init(
        text: String,
        tint: NSColor,
        showsDot: Bool = false,
        style: DevTypeTextStyle = .micro,
        weight: NSFont.Weight = .semibold,
        family: DevTypeFontFamily = .system,
        statusSymbol: String? = nil,
        truncates: Bool = false
    ) {
        self.tint = tint
        self.showsDot = showsDot
        self.textStyle = style
        self.fontWeight = weight
        self.fontFamily = family
        self.statusSymbolName = statusSymbol
        self.lastSnapshot = ThemeEngine.shared.snapshot
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        if truncates { label.lineBreakMode = .byTruncatingTail }
        setup()
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setup() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.textColor = tint
        dot.wantsLayer = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer?.cornerRadius = 3
        dot.isHidden = !showsDot
        statusIconView.translatesAutoresizingMaskIntoConstraints = false
        statusIconView.imageScaling = .scaleProportionallyUpOrDown
        statusIconView.isHidden = true
        statusIconView.dtSetAccessibilityElement(false)
        addSubview(dot)
        addSubview(statusIconView)
        addSubview(label)

        // A pill sits next to flexible text in most of its callers. Without these
        // priorities Auto Layout is free to satisfy a `<=` gap by squeezing the
        // badge — the label inside collapses and the pill renders as a bare
        // circle. Resisting compression above the default makes the *neighbour*
        // truncate instead, which is the intended behaviour everywhere.
        label.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh + 1, for: .horizontal)
        setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        setContentHuggingPriority(.defaultHigh + 1, for: .horizontal)

        if showsDot {
            NSLayoutConstraint.activate([
                dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                dot.centerYAnchor.constraint(equalTo: centerYAnchor),
                dot.widthAnchor.constraint(equalToConstant: 6),
                dot.heightAnchor.constraint(equalToConstant: 6),

                statusIconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
                statusIconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                statusIconView.widthAnchor.constraint(equalToConstant: 11),
                statusIconView.heightAnchor.constraint(equalToConstant: 11),

                label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6)
            ])
        } else {
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
            ])
        }
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        label.font = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        applyTint()
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private func resolvedStatusSymbolName() -> String {
        if let statusSymbolName { return statusSymbolName }
        if tint === DevTypeTheme.statusGreen { return "checkmark.circle.fill" }
        if tint === DevTypeTheme.statusOrange || tint === DevTypeTheme.accent || tint === DevTypeTheme.accentBright {
            return "exclamationmark.triangle.fill"
        }
        if tint === DevTypeTheme.statusBlue { return "lock.shield.fill" }
        return "circle.inset.filled"
    }

    /// `NSView` has no intrinsic content size, so the old
    /// `cornerRadius = intrinsicContentSize.height / 2` evaluated to `-0.5`,
    /// which Core Animation clamps to 0 — a square badge. `layout()` corrected it
    /// afterwards, but only when a layout pass actually ran, so a re-`configure`d
    /// table cell whose geometry had not changed kept the squared-off radius.
    /// That is why some trigger pills rendered as pills and others as rectangles.
    private func updateCornerRadius() {
        let height = bounds.height > 0 ? bounds.height : fittingSize.height
        layer?.cornerRadius = max(0, height / 2)
    }

    private func applyTint() {
        updateCornerRadius()
        let highContrast = lastSnapshot.increaseContrast
        let useNonColorGlyph = showsDot && lastSnapshot.differentiateWithoutColor
        dot.isHidden = !showsDot || useNonColorGlyph
        statusIconView.isHidden = !useNonColorGlyph
        if useNonColorGlyph {
            statusIconView.image = DevTypeTheme.tintedSymbol(
                resolvedStatusSymbolName(),
                size: lastSnapshot.scaled(10),
                weight: .semibold,
                color: tint
            )
        }
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = tint.withAlphaComponent(highContrast ? 0.22 : 0.15).cgColor
            layer?.borderWidth = lastSnapshot.borderWidth
            layer?.borderColor = tint.withAlphaComponent(highContrast ? 0.72 : 0.40).cgColor
            dot.layer?.backgroundColor = tint.cgColor
        }
        label.textColor = tint
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    func update(text: String, tint newTint: NSColor) {
        // Runs AutoLayout via `invalidateIntrinsicContentSize()` / `applyTint()`; off-main
        // this aborts the process inside CoreAutoLayout. Fail here instead, in debug.
        assertMainThread()
        label.stringValue = text
        tint = newTint
        applyTint()
        // §5.1: the badge is a status affordance; expose its text as an AX value.
        setAccessibilityValue(text)
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    /// §4.7: attributed variant so search highlighting can reach the trigger pill.
    /// `applyTint()` writes `label.textColor`, which would rebuild a plain string,
    /// so the attributed value is assigned last.
    func update(attributed: NSAttributedString, tint newTint: NSColor) {
        tint = newTint
        applyTint()
        label.attributedStringValue = attributed
        setAccessibilityValue(attributed.string)
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        updateCornerRadius()
    }
}

// MARK: - Marquee label

/// Single-line label that scrolls its text right-to-left when the text is wider
/// than the width it was handed, so a long replacement can be read in full
/// without opening the editor.
///
/// Scrolling is opt-in per instance via `isScrolling` rather than automatic: the
/// snippet list turns it on only for the row under the pointer. Fifty rows of
/// simultaneously moving text would be unreadable, and animating every visible
/// cell keeps the compositor busy for no benefit.
///
/// The seamless wrap comes from drawing the string twice — the second copy sits
/// one `gap` past the end of the first, and the track slides by exactly
/// `textWidth + gap` per cycle, which lands the copy precisely where the
/// original started.
final class MarqueeLabel: NSView, ThemeReactive {
    /// Points travelled per second once the text starts moving.
    private static let speed: CGFloat = 40
    /// Blank run between the end of the text and the start of the repeat.
    private static let gap: CGFloat = 56
    /// Beat at the head of each pass, so the start of the text is readable
    /// before it slides away.
    private static let hold: CFTimeInterval = 0.9
    private static let animationKey = "marquee"

    private let track = NSView()
    private let primary = NSTextField(labelWithString: "")
    private let secondary = NSTextField(labelWithString: "")
    private let textStyle: DevTypeTextStyle
    private let fontWeight: NSFont.Weight
    private let fontFamily: DevTypeFontFamily
    private var lineHeight: CGFloat
    private var lastSnapshot: ThemeSnapshot
    /// Distance the currently-installed animation was built for, so `layout()`
    /// can run as often as it likes without restarting (and visibly jumping) it.
    private var animatedDistance: CGFloat = -1
    /// Measured width of the text. `layout()` and `intrinsicContentSize` run far more often than
    /// the string changes, and the string can be a whole snippet body. Cleared by `stringValue`
    /// and theme broadcasts.
    private var cachedTextWidth: CGFloat?

    /// Whether this label *wants* to scroll. It still only moves when the text
    /// actually overflows and the user has not asked for reduced motion.
    var isScrolling = false {
        didSet {
            guard isScrolling != oldValue else { return }
            needsLayout = true
        }
    }

    var stringValue: String {
        get { primary.stringValue }
        set {
            guard newValue != primary.stringValue else { return }
            primary.stringValue = newValue
            secondary.stringValue = newValue
            cachedTextWidth = nil
            invalidateIntrinsicContentSize()
            animatedDistance = -1
            needsLayout = true
        }
    }

    var textColor: NSColor? {
        get { primary.textColor }
        set {
            primary.textColor = newValue
            secondary.textColor = newValue
        }
    }

    init(
        style: DevTypeTextStyle,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system,
        color: NSColor
    ) {
        let snapshot = ThemeEngine.shared.snapshot
        let resolvedFont = snapshot.font(for: style, weight: weight, family: family)
        self.textStyle = style
        self.fontWeight = weight
        self.fontFamily = family
        self.lastSnapshot = snapshot
        self.lineHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: resolvedFont]).height)
        super.init(frame: .zero)
        configure(font: resolvedFont, color: color)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    private func configure(font: NSFont, color: NSColor) {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        // Without this the second copy and the overflowing text spill across the
        // trigger pill — AppKit does not clip to bounds on its own.
        layer?.masksToBounds = true

        track.wantsLayer = true
        for field in [primary, secondary] {
            field.font = font
            field.textColor = color
            field.lineBreakMode = .byTruncatingTail
            field.isSelectable = false
            track.addSubview(field)
        }
        secondary.isHidden = true
        addSubview(track)

        // In a row this is the element that gives way: it clips rather than
        // pushing the trigger pill or the title around.
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        let resolvedFont = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        primary.font = resolvedFont
        secondary.font = resolvedFont
        lineHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: resolvedFont]).height)
        cachedTextWidth = nil
        invalidateIntrinsicContentSize()
        animatedDistance = -1
        needsLayout = true
    }

    private var textWidth: CGFloat {
        if let cachedTextWidth { return cachedTextWidth }
        guard let font = primary.font else { return 0 }
        let width = (primary.stringValue as NSString).size(withAttributes: [.font: font]).width
        cachedTextWidth = width
        return width
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(textWidth), height: lineHeight)
    }

    override func layout() {
        super.layout()
        let full = ceil(textWidth)
        let height = bounds.height
        let overflows = full > bounds.width + 0.5
        let moving = isScrolling && overflows && !lastSnapshot.reduceMotion

        // A truncating tail would put an ellipsis in the middle of the scroll.
        primary.lineBreakMode = moving ? .byClipping : .byTruncatingTail
        track.frame = NSRect(
            x: 0,
            y: 0,
            width: moving ? full * 2 + Self.gap : bounds.width,
            height: height
        )
        primary.frame = NSRect(x: 0, y: 0, width: moving ? full : bounds.width, height: height)
        secondary.frame = NSRect(x: full + Self.gap, y: 0, width: full, height: height)
        secondary.isHidden = !moving

        syncAnimation(moving: moving, distance: full + Self.gap)
    }

    /// `transform.translation.x` rather than `position.x`: translation is
    /// relative, so re-running `layout()` (which rewrites `track.frame`, and with
    /// it the layer's position) cannot leave the animation's endpoints stale.
    private func syncAnimation(moving: Bool, distance: CGFloat) {
        guard moving, distance > 0 else {
            track.layer?.removeAnimation(forKey: Self.animationKey)
            animatedDistance = -1
            return
        }
        let installed = track.layer?.animation(forKey: Self.animationKey) != nil
        guard !installed || animatedDistance != distance else { return }
        animatedDistance = distance

        let travel = CFTimeInterval(distance / Self.speed)
        let total = travel + Self.hold
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [0, 0, -distance]
        animation.keyTimes = [0, NSNumber(value: Self.hold / total), 1]
        animation.timingFunctions = [
            CAMediaTimingFunction(name: .linear),
            CAMediaTimingFunction(name: .linear)
        ]
        animation.duration = total
        animation.repeatCount = .infinity
        track.layer?.add(animation, forKey: Self.animationKey)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A recycled cell that has left the hierarchy should not keep a repeating
        // animation alive on its layer.
        if window == nil {
            isScrolling = false
            track.layer?.removeAnimation(forKey: Self.animationKey)
            animatedDistance = -1
        }
    }
}

// MARK: - Key cap

/// Tiny keyboard-key chip used for shortcut hints (↩, esc, ⌘1…).
final class KeyCapView: NSView, ThemeReactive {
    private let label: NSTextField
    private var lastSnapshot: ThemeSnapshot

    init(_ text: String) {
        label = NSTextField(labelWithString: text)
        lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        label.textColor = DevTypeTheme.textSecondary
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 5
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1.5)
        ])
        // §5.1: key caps are decorative hints — the enclosing row speaks for them.
        dtApplyAccessibility(isElement: false)
        label.dtSetAccessibilityElement(false)
        ThemeEngine.shared.register(self)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        label.font = snapshot.font(for: .tiny, weight: .semibold)
        applyThemeColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    private func applyThemeColors() {
        let highContrast = lastSnapshot.increaseContrast
        dtPerformWithEffectiveAppearance {
            // §5.3: dynamic overlays — the white fills disappeared in Light Mode.
            layer?.backgroundColor = DevTypeTheme.contrastOverlay(highContrast ? 0.12 : 0.07).cgColor
            layer?.borderWidth = lastSnapshot.borderWidth
            layer?.borderColor = DevTypeTheme.contrastOverlay(highContrast ? 0.45 : 0.20).cgColor
        }
    }

    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    func update(text: String) {
        label.stringValue = text
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Icon badge

/// SF symbol centered in a tinted, rounded square — card headers, status rows.
final class IconBadgeView: NSView, ThemeReactive {
    private let imageView = NSImageView()
    private var symbolName: String
    private var tint: NSColor
    private let pointSize: CGFloat
    private var lastSnapshot: ThemeSnapshot

    init(symbol: String, tint: NSColor = DevTypeTheme.accent, size: CGFloat = 30, pointSize: CGFloat = 13) {
        self.symbolName = symbol
        self.tint = tint
        self.pointSize = pointSize
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        dtSetAccessibilityElement(false)
        layer?.cornerRadius = size * 0.28
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.dtSetAccessibilityElement(false)
        setSymbol(symbol, tint: tint)
        addSubview(imageView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: size * 0.62),
            imageView.heightAnchor.constraint(equalToConstant: size * 0.62)
        ])
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        applyTint()
    }

    private func applyTint() {
        let highContrast = lastSnapshot.increaseContrast
        dtPerformWithEffectiveAppearance {
            imageView.image = DevTypeTheme.tintedSymbol(
                symbolName,
                size: pointSize,
                weight: .semibold,
                color: tint
            )
            layer?.backgroundColor = tint.withAlphaComponent(highContrast ? 0.22 : 0.16).cgColor
            layer?.borderWidth = lastSnapshot.borderWidth
            layer?.borderColor = tint.withAlphaComponent(highContrast ? 0.60 : 0.34).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    func setSymbol(_ name: String, tint newTint: NSColor) {
        symbolName = name
        tint = newTint
        // §5.1: an icon chip is decoration next to a labelled title in every
        // current call site — keep it out of the AX tree rather than announcing
        // an unlabeled image.
        imageView.dtSetAccessibilityElement(false)
        dtApplyAccessibility(isElement: false)
        applyTint()
    }

}

// MARK: - Shared contrast-aware selection styling

/// Resolved fill, border, and non-color indicator styling for custom selected rows.
struct SelectionHighlightStyle {
    static let leadingIndicatorBarWidth: CGFloat = 3

    let fillColor: NSColor
    let strokeColor: NSColor?
    let strokeWidth: CGFloat
    let showsLeadingIndicatorBar: Bool
}

extension DevTypeTheme {
    /// Returns contrast- and Differentiate Without Color–aware selection styling shared by
    /// `RoundedSelectionRowView` and custom controls such as `SidebarNavRow`.
    static func selectionHighlightStyle(
        for snapshot: ThemeSnapshot,
        isEmphasized: Bool = true,
        isHovering: Bool = false,
        baseFillAlpha: CGFloat = 0.32
    ) -> SelectionHighlightStyle {
        let highContrast = snapshot.increaseContrast
        if isEmphasized {
            let fillAlpha: CGFloat
            if highContrast {
                fillAlpha = isHovering ? 0.46 : 0.42
            } else {
                fillAlpha = isHovering ? min(baseFillAlpha + 0.06, 0.38) : baseFillAlpha
            }
            return SelectionHighlightStyle(
                fillColor: accent.withAlphaComponent(fillAlpha),
                strokeColor: accent.withAlphaComponent(highContrast ? 0.85 : 0.45),
                strokeWidth: snapshot.strongBorderWidth,
                showsLeadingIndicatorBar: snapshot.differentiateWithoutColor
            )
        } else {
            return SelectionHighlightStyle(
                fillColor: contrastOverlay(highContrast ? 0.22 : 0.12),
                strokeColor: highContrast ? contrastOverlay(0.48) : nil,
                strokeWidth: snapshot.borderWidth,
                showsLeadingIndicatorBar: false
            )
        }
    }

    /// Draws the 3pt leading non-color selection bar inside `rect` when
    /// `ThemeSnapshot.differentiateWithoutColor` is active.
    static func drawSelectionIndicatorBar(in rect: NSRect) {
        let barHeight = max(0, rect.height - 8)
        guard barHeight > 0 else { return }
        let indicator = NSBezierPath(
            roundedRect: NSRect(
                x: rect.minX + 1,
                y: rect.minY + 4,
                width: SelectionHighlightStyle.leadingIndicatorBarWidth,
                height: barHeight
            ),
            xRadius: 1.5,
            yRadius: 1.5
        )
        accentBright.setFill()
        indicator.fill()
    }
}

// MARK: - Rounded table selection

/// Row view that paints DevType's rounded crimson selection.
final class RoundedSelectionRowView: NSTableRowView, ThemeReactive {
    static let defaultSelectionRadius: CGFloat = 9
    static let defaultSelectionInset = NSEdgeInsets(top: 2.5, left: 6, bottom: 2.5, right: 6)

    var selectionRadius: CGFloat = RoundedSelectionRowView.defaultSelectionRadius
    var selectionInset = RoundedSelectionRowView.defaultSelectionInset
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        needsDisplay = true
    }

    /// True when the leading non-color / high-contrast selection bar is rendered for this row.
    var isShowingSelectionIndicatorBar: Bool {
        isSelected && (lastSnapshot.increaseContrast || lastSnapshot.differentiateWithoutColor)
    }

    /// Identifier every table dequeues this row view under.
    ///
    /// All five `rowViewForRow` implementations used to `return RoundedSelectionRowView()` —
    /// a new object, with no identifier, for every row that scrolled into view.
    /// `NSTableView` recycles row views only through `makeView(withIdentifier:owner:)`, so
    /// each scrolled row paid an allocation plus layer setup that the cell views beside it
    /// (which were dequeued correctly) did not.
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("DevTypeRoundedSelectionRow")

    /// Dequeues a recycled row view, or makes one and tags it so it can be recycled next time.
    ///
    /// Callers that customise `selectionRadius` / `selectionInset` must set them on the value
    /// returned here: a recycled row carries whatever the previous table left on it, which is
    /// why this resets both to the defaults first.
    static func dequeue(from tableView: NSTableView, owner: Any?) -> RoundedSelectionRowView {
        let row: RoundedSelectionRowView
        if let reused = tableView.makeView(withIdentifier: reuseIdentifier, owner: owner)
            as? RoundedSelectionRowView {
            row = reused
        } else {
            row = RoundedSelectionRowView()
            row.identifier = reuseIdentifier
        }
        row.selectionRadius = defaultSelectionRadius
        row.selectionInset = defaultSelectionInset
        return row
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let rect = NSRect(
            x: bounds.origin.x + selectionInset.left,
            y: bounds.origin.y + selectionInset.top,
            width: bounds.width - selectionInset.left - selectionInset.right,
            height: bounds.height - selectionInset.top - selectionInset.bottom
        )
        let path = NSBezierPath(roundedRect: rect, xRadius: selectionRadius, yRadius: selectionRadius)
        let style = DevTypeTheme.selectionHighlightStyle(
            for: lastSnapshot,
            isEmphasized: isEmphasized
        )
        style.fillColor.setFill()
        path.fill()
        if let strokeColor = style.strokeColor {
            strokeColor.setStroke()
            path.lineWidth = style.strokeWidth
            path.stroke()
        }
        if style.showsLeadingIndicatorBar {
            DevTypeTheme.drawSelectionIndicatorBar(in: rect)
        }
    }

    override var isEmphasized: Bool {
        get { super.isEmphasized }
        set { super.isEmphasized = newValue }
    }
}

// MARK: - Styled text input

/// Rounded, crimson-focus text field matching the glass theme.
final class GlassTextField: ThemedTextField {
    private let focusRing = DevTypeFocusRing(requiresFullKeyboardAccess: false)
    var focusRingCornerRadius: CGFloat = 5
    var onFocus: (() -> Void)?

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }

    override init(
        style: DevTypeTextStyle = .body,
        weight: NSFont.Weight = .regular,
        family: DevTypeFontFamily = .system,
        minimumHeight: CGFloat? = nil
    ) {
        super.init(style: style, weight: weight, family: family, minimumHeight: minimumHeight)
        isBezeled = true
        bezelStyle = .roundedBezel
        textColor = DevTypeTheme.textPrimary
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            onFocus?()
            focusRing.didBecomeFirstResponder(in: self)
        }
        needsDisplay = true
        return result
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        focusRing.didResignFirstResponder(in: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: focusRingCornerRadius, policy: focusRing)
    }
}

// MARK: - Adaptive Bar Container

/// Theme-reactive bar container that wraps `CapsuleButton` rows or status controls with
/// edge padding and an optional top hairline, deriving its height from its children instead
/// of a fixed unscaled height constraint.
final class ThemedBarContainer: NSView, ThemeReactive {
    let contentView = NSView()
    private let baseMinimumHeight: CGFloat
    private var minHeightConstraint: NSLayoutConstraint?

    init(
        verticalPadding: CGFloat = 8,
        horizontalPadding: CGFloat = 0,
        topPadding: CGFloat? = nil,
        bottomPadding: CGFloat? = nil,
        minimumHeight: CGFloat = 0,
        showsTopHairline: Bool = false,
        hairlineInset: CGFloat = 10
    ) {
        self.baseMinimumHeight = minimumHeight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)

        let top = topPadding ?? verticalPadding
        let bottom = bottomPadding ?? verticalPadding
        let minHeight = heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight)
        minHeightConstraint = minHeight

        var constraints: [NSLayoutConstraint] = [
            contentView.topAnchor.constraint(equalTo: topAnchor, constant: top),
            contentView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottom),
            contentView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPadding),
            contentView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPadding),
            minHeight
        ]

        if showsTopHairline {
            let hairline = DevTypeTheme.makeHairline()
            addSubview(hairline)
            constraints.append(contentsOf: [
                hairline.topAnchor.constraint(equalTo: topAnchor),
                hairline.leadingAnchor.constraint(equalTo: leadingAnchor, constant: hairlineInset),
                hairline.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -hairlineInset)
            ])
        }

        NSLayoutConstraint.activate(constraints)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        if baseMinimumHeight > 0 {
            minHeightConstraint?.constant = snapshot.scaled(baseMinimumHeight)
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
}

// MARK: - Adaptive Sheet Scroll Container

/// Flipped document host for `ThemedSheetScrollContainer` so top-to-bottom Auto Layout
/// forms stay anchored at the top edge when scrolled.
private final class FlippedSheetDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Sheet layout container with a vertically scrollable `bodyView` above a pinned `footerView`.
///
/// At 1.0× scale on standard displays the form fits without visible scrollbars; when
/// `WindowContentSizeLock` clamps a scaled sheet to a compact `visibleFrame`, vertical
/// scrolling engages automatically while footer actions stay visible and reachable.
final class ThemedSheetScrollContainer: NSView, ThemeReactive {
    let scrollView = NSScrollView()
    let bodyView: NSView = FlippedSheetDocumentView()
    let footerView = NSView()
    private(set) var isClamped = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .allowed

        bodyView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = bodyView

        footerView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(scrollView)
        addSubview(footerView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerView.topAnchor),

            bodyView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            bodyView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            bodyView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            footerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Whether the scrollable body currently exceeds the visible scroll viewport.
    var isVerticalScrollingNeeded: Bool {
        bodyView.bounds.height > scrollView.contentView.bounds.height + 0.5
    }

    func setClamped(_ clamped: Bool) {
        isClamped = clamped
        updateScrollerVisibility()
    }

    override func layout() {
        super.layout()
        updateScrollerVisibility()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        needsLayout = true
        updateScrollerVisibility()
    }

    private func updateScrollerVisibility() {
        let needsScroll = isClamped || isVerticalScrollingNeeded
        // An overlay scroller is invisible until something scrolls, so flash it when the body
        // first outgrows its viewport; otherwise nothing says there is more below.
        if needsScroll, !scrollView.hasVerticalScroller, window?.isVisible == true {
            defer { scrollView.flashScrollers() }
        }
        scrollView.hasVerticalScroller = needsScroll
        scrollView.autohidesScrollers = !isClamped
    }
}

// MARK: - Shared inset focus ring

/// Shared keyboard focus-ring helper for custom borderless controls.
///
/// Draws an inset focus border strictly inside `view.bounds` so it is never clipped
/// by scrolling containers (such as `ThemedSheetScrollContainer`) or `masksToBounds`
/// layers. Observes `NSWindow.didBecomeKeyNotification`, `NSWindow.didResignKeyNotification`,
/// Full Keyboard Access, Light/Dark appearance, and `DevTypeAccessibility` display options.
final class DevTypeFocusRing {
    /// Internal test overrides; `nil` in production so live AppKit state governs.
    static var fullKeyboardAccessOverride: Bool?
    static var keyWindowOverride: Bool?

    static let standardLineWidth: CGFloat = 2.0
    static let highContrastLineWidth: CGFloat = 2.5

    let requiresFullKeyboardAccess: Bool

    private weak var observedView: NSView?
    private var windowObservers: [NSObjectProtocol] = []
    private var observedKeyState: Bool?

    init(requiresFullKeyboardAccess: Bool = true) {
        self.requiresFullKeyboardAccess = requiresFullKeyboardAccess
    }

    deinit {
        removeWindowObservers()
    }

    /// Re-attaches window key observers whenever `view` moves to or leaves a window.
    func attach(to view: NSView) {
        observedView = view
        removeWindowObservers()
        observedKeyState = nil

        // Display options (Increase Contrast changes the ring's width and colour) arrive through
        // ThemeEngine, the app's single observer; it holds subscribers weakly and register is
        // idempotent, so re-attaching on every window move is safe.
        MainActor.assumeIsolated {
            ThemeEngine.shared.register(self, applyImmediately: false)
        }

        guard let window = view.window else {
            view.needsDisplay = true
            return
        }

        let becomeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.observedKeyState = true
            self?.observedView?.needsDisplay = true
        }
        let resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.observedKeyState = false
            self?.observedView?.needsDisplay = true
        }
        windowObservers = [becomeObserver, resignObserver]
        view.needsDisplay = true
    }

    /// Call from `becomeFirstResponder()` after `super.becomeFirstResponder()` succeeds.
    func didBecomeFirstResponder(in view: NSView) {
        observedView = view
        view.scrollToVisible(view.bounds)
        view.needsDisplay = true
    }

    /// Call from `resignFirstResponder()` or `textDidEndEditing(_:)`.
    func didResignFirstResponder(in view: NSView) {
        observedView = view
        view.needsDisplay = true
    }

    /// Returns `true` if `view` (or its active field editor) is currently first responder.
    static func isFirstResponder(_ view: NSView) -> Bool {
        guard let window = view.window, let responder = window.firstResponder else { return false }
        if responder === view { return true }
        if let textField = view as? NSTextField,
           let editor = textField.currentEditor(),
           responder === editor {
            return true
        }
        return false
    }

    static var isFullKeyboardAccessEnabled: Bool {
        fullKeyboardAccessOverride ?? NSApp?.isFullKeyboardAccessEnabled ?? false
    }

    static func lineWidth(increaseContrast: Bool = DevTypeAccessibility.increaseContrast) -> CGFloat {
        increaseContrast ? highContrastLineWidth : standardLineWidth
    }

    static func strokeColor(increaseContrast: Bool = DevTypeAccessibility.increaseContrast) -> NSColor {
        increaseContrast ? DevTypeTheme.focusRingHighContrast : DevTypeTheme.accentBright
    }

    /// Computes the stroked rect inset by half the stroke width so every pixel
    /// of the ring remains strictly inside `bounds`.
    static func ringRect(for bounds: NSRect, lineWidth: CGFloat) -> NSRect {
        let inset = lineWidth / 2
        return bounds.insetBy(dx: inset, dy: inset)
    }

    /// Returns `true` when the focus ring should currently be rendered for `view`.
    func shouldDraw(for view: NSView) -> Bool {
        guard let window = view.window else { return false }
        guard Self.isFirstResponder(view) else { return false }
        let isKey = Self.keyWindowOverride ?? observedKeyState ?? window.isKeyWindow
        guard isKey else { return false }
        if requiresFullKeyboardAccess && !Self.isFullKeyboardAccessEnabled {
            return false
        }
        return true
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
    }
}

/// Borderless inline `NSTextField` that draws a shared `DevTypeFocusRing` inside its bounds.
final class FocusRingTextField: NSTextField {
    private let focusRing = DevTypeFocusRing(requiresFullKeyboardAccess: false)
    var focusRingCornerRadius: CGFloat = 5

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        focusRing.didResignFirstResponder(in: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: focusRingCornerRadius, policy: focusRing)
    }
}

/// Insets the text of a `GlassTokenField` so tokens and the placeholder clear its border, both at
/// rest and while the field editor is up.
private final class GlassTokenFieldCell: NSTokenFieldCell {
    static let inset = NSSize(width: 4, height: 4)

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        super.drawingRect(forBounds: rect.insetBy(dx: Self.inset.width, dy: Self.inset.height))
    }
}

/// Theme-reactive `NSTokenField` matching `DevTypeTheme` glass styling with an inset
/// `DevTypeFocusRing` that stays strictly inside `bounds`.
///
/// Tokens wrap, and the field reports the height they need at its current width. A single-line
/// field cut off every token past its right edge with nothing to show there were more.
final class GlassTokenField: NSTokenField, ThemeReactive, AdaptiveFlowRowSizing {
    private let focusRing = DevTypeFocusRing(requiresFullKeyboardAccess: false)
    var focusRingCornerRadius: CGFloat = 6

    private var textStyle: DevTypeTextStyle
    private var fontWeight: NSFont.Weight
    private var fontFamily: DevTypeFontFamily
    private var lastSnapshot: ThemeSnapshot
    private var themedPlaceholderText: String?
    private var themedPlaceholderColor: NSColor = DevTypeTheme.textTertiary

    override static var cellClass: AnyClass? {
        get { GlassTokenFieldCell.self }
        set { _ = newValue }
    }

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }

    /// Highlights the token field border with the crimson validation tint when `true`.
    var isInvalid = false {
        didSet {
            guard isInvalid != oldValue else { return }
            updateChromeColors()
        }
    }

    init(
        style: DevTypeTextStyle = .caption2,
        weight: NSFont.Weight = .medium,
        family: DevTypeFontFamily = .system
    ) {
        self.textStyle = style
        self.fontWeight = weight
        self.fontFamily = family
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        tokenStyle = .rounded
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = false
        cell?.usesSingleLineMode = false
        cell?.isScrollable = false
        cell?.wraps = true
        lineBreakMode = .byWordWrapping
        wantsLayer = true
        layer?.cornerRadius = focusRingCornerRadius
        layer?.borderWidth = 1
        setContentCompressionResistancePriority(.required, for: .vertical)
        ThemeEngine.shared.register(self)
        updateChromeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Installs a theme-reactive attributed placeholder whose font re-scales on every
    /// `ThemeEngine` broadcast.
    func setThemedPlaceholder(
        _ text: String,
        color: NSColor = DevTypeTheme.textTertiary
    ) {
        themedPlaceholderText = text
        themedPlaceholderColor = color
        refreshThemedPlaceholder(using: lastSnapshot)
    }

    /// Committed non-empty string tokens currently held in `objectValue`.
    var committedTokens: [String] {
        if let tokens = objectValue as? [String] {
            return tokens
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let items = objectValue as? [Any] {
            return items
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let single = objectValue as? String {
            let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return []
    }

    /// Existing tokens currently surviving in the field. When the field editor is active
    /// and the user has deleted all token attachments, returns `[]` even before editing ends.
    var liveCommittedTokens: [String] {
        if let editor = currentEditor(),
           let attachmentScalar = UnicodeScalar(NSTextAttachment.character) {
            let attachmentCount = editor.string.unicodeScalars.filter { $0 == attachmentScalar }.count
            if attachmentCount == 0 {
                return []
            }
        }
        return committedTokens
    }

    /// Plain text currently being typed in the active field editor that has not yet
    /// been finalized into token attachments.
    var uncommittedEditorText: String {
        guard let editor = currentEditor() else { return "" }
        return Self.extractUncommittedText(from: editor.string)
    }

    static func extractUncommittedText(from editorString: String) -> String {
        guard let attachmentScalar = UnicodeScalar(NSTextAttachment.character) else {
            return editorString
        }
        let filtered = editorString.unicodeScalars.filter { $0 != attachmentScalar }
        return String(String.UnicodeScalarView(filtered))
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let resolvedFont = font ?? lastSnapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        let lineHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: resolvedFont]).height)
        let chrome = 2 * GlassTokenFieldCell.inset.height
        return NSSize(width: base.width, height: max(ceil(textHeight()) + chrome, lineHeight + chrome))
    }

    /// The chrome is drawn on the frame itself, so the frame is what lines up with other fields.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    /// Width all tokens need on one line, including the field's insets.
    var preferredFlowRowWidth: CGFloat {
        guard let cell, !committedTokens.isEmpty else { return 0 }
        let unbounded = NSRect(x: 0, y: 0, width: 10_000, height: 10_000)
        return ceil(cell.cellSize(forBounds: unbounded).width) + 2 * GlassTokenFieldCell.inset.width
    }

    private func textHeight() -> CGFloat {
        guard bounds.width > 2 * GlassTokenFieldCell.inset.width, let cell else { return 0 }
        // While editing, the field editor holds the live text and the cell still has the old value.
        if let editor = currentEditor() as? NSTextView,
           let container = editor.textContainer, let manager = editor.layoutManager {
            manager.ensureLayout(for: container)
            return manager.usedRect(for: container).height
        }
        let available = NSRect(x: 0, y: 0, width: bounds.width - 2 * GlassTokenFieldCell.inset.width, height: 10_000)
        return cell.cellSize(forBounds: available).height
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged { invalidateIntrinsicContentSize() }
    }

    override var objectValue: Any? {
        didSet { tokensDidChange() }
    }

    private func tokensDidChange() {
        invalidateIntrinsicContentSize()
        (superview as? AdaptiveFlowRow)?.invalidateLayout()
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        invalidateIntrinsicContentSize()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        refreshThemedPlaceholder(using: snapshot)
        updateChromeColors()
        invalidateIntrinsicContentSize()
    }

    private func refreshThemedPlaceholder(using snapshot: ThemeSnapshot) {
        guard let themedPlaceholderText else { return }
        let placeholderFont = snapshot.font(for: textStyle, weight: fontWeight, family: fontFamily)
        placeholderAttributedString = NSAttributedString(
            string: themedPlaceholderText,
            attributes: [
                .font: placeholderFont,
                .foregroundColor: themedPlaceholderColor
            ]
        )
    }

    private func updateChromeColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.textColor = DevTypeTheme.textPrimary
            self.layer?.backgroundColor = DevTypeTheme.subtleControlFill.cgColor
            let borderColor = self.isInvalid
                ? DevTypeTheme.accentBright.withAlphaComponent(0.70)
                : DevTypeTheme.subtleControlBorder
            self.layer?.borderColor = borderColor.cgColor
        }
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
        updateChromeColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeColors()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        focusRing.didResignFirstResponder(in: self)
        tokensDidChange()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: focusRingCornerRadius, policy: focusRing)
    }
}

extension DevTypeFocusRing: ThemeReactive {
    func applyTheme(_ snapshot: ThemeSnapshot) {
        observedView?.needsDisplay = true
    }
}

private var dtFocusRingKey: UInt8 = 0

extension NSView {
    /// Lazily associates a `DevTypeFocusRing` policy with this view so custom borderless
    /// controls share key-window, Full Keyboard Access, and scroll-into-view behavior
    /// without duplicating stored policy properties.
    func dtFocusRing(requiresFullKeyboardAccess: Bool = true) -> DevTypeFocusRing {
        if let existing = objc_getAssociatedObject(self, &dtFocusRingKey) as? DevTypeFocusRing {
            return existing
        }
        let ring = DevTypeFocusRing(requiresFullKeyboardAccess: requiresFullKeyboardAccess)
        objc_setAssociatedObject(
            self,
            &dtFocusRingKey,
            ring,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        return ring
    }

    /// Re-attaches window key observers for this view's associated `DevTypeFocusRing`.
    /// Call from `viewDidMoveToWindow()`.
    /// An explicit `requiresFullKeyboardAccess` always wins: if a ring was already created
    /// lazily (for example by a draw or responder change before the view reached a window)
    /// with a different policy, it is replaced rather than silently kept.
    func dtAttachFocusRing(requiresFullKeyboardAccess: Bool = true) {
        var ring = dtFocusRing(requiresFullKeyboardAccess: requiresFullKeyboardAccess)
        if ring.requiresFullKeyboardAccess != requiresFullKeyboardAccess {
            ring = DevTypeFocusRing(requiresFullKeyboardAccess: requiresFullKeyboardAccess)
            objc_setAssociatedObject(
                self,
                &dtFocusRingKey,
                ring,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
        ring.attach(to: self)
    }

    /// Scrolls this view into view and redraws its associated `DevTypeFocusRing`.
    /// Call from `becomeFirstResponder()` after `super.becomeFirstResponder()` succeeds.
    func dtFocusRingDidBecomeFirstResponder() {
        dtFocusRing().didBecomeFirstResponder(in: self)
    }

    /// Redraws this view to clear its associated `DevTypeFocusRing`.
    /// Call from `resignFirstResponder()` after `super.resignFirstResponder()` succeeds.
    func dtFocusRingDidResignFirstResponder() {
        dtFocusRing().didResignFirstResponder(in: self)
    }

    /// Returns `true` when this view's associated `DevTypeFocusRing` should currently render.
    var dtIsShowingFocusRing: Bool {
        dtFocusRing().shouldDraw(for: self)
    }
}

// MARK: - §X3 — window frame persistence

extension NSWindow {
    /// Remembers this window's size and position across launches.
    ///
    /// No window in DevType did. Every one was created at a fixed `setContentSize` and
    /// `center()`ed, so a user who works in a wide Snippet Manager on a large display
    /// re-established it every morning — the controllers are retained, so a resize survived
    /// within a session and was discarded at quit.
    ///
    /// Two calls, in this order, because they do different jobs and it is easy to assume
    /// otherwise: `setFrameUsingName` *restores* a saved frame and reports whether it found one,
    /// while `setFrameAutosaveName` only *registers* the name so future moves are saved. Calling
    /// the second alone — the obvious-looking one-liner — persists nothing on the way back in.
    ///
    /// Centring is folded in here and skipped when a frame was restored, so a first run keeps
    /// the size the caller asked for and lands in the middle, exactly as before.
    ///
    /// A frame saved on a display that is no longer attached can restore off-screen, so it is
    /// re-centred when it does not intersect any current screen.
    func dtRestoreFrame(named name: String) {
        let autosaveName = NSWindow.FrameAutosaveName(name)
        let restored = setFrameUsingName(autosaveName)
        setFrameAutosaveName(autosaveName)
        if !restored || !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            center()
        }
    }
}

// MARK: - Empty state

/// Centered placeholder for an empty list: icon badge, title, subtitle, and an optional
/// call-to-action capsule.
///
/// Shared by the snippet manager and the Secrets manager. The two differ only in the badge
/// symbol and their strings, so the layout is one decision rather than two. The Secrets manager
/// previously hand-composed the same primitives in a stack view: not broken, but a second
/// arrangement to keep in step, and the constraint reasoning recorded below — which is the
/// residue of a real bug — applied to only one of them.
final class EmptyStateView: NSView {
    private let badge: IconBadgeView
    private let titleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textSecondary)
    private let subtitleLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textTertiary, wrapping: true)
    let ctaButton = CapsuleButton(title: "", symbol: "plus", style: .primary, target: nil, action: nil)

    /// - Parameters:
    ///   - symbol: the badge glyph. The only thing the two managers disagree about.
    ///   - ctaIdentifier: set once here rather than in `configure`, because an identifier is the
    ///     button's identity and `configure` only runs while the list is empty — a caller that
    ///     set it there would find the button unidentifiable in every other state.
    init(symbol: String = "text.badge.plus", ctaIdentifier: String? = nil) {
        self.badge = IconBadgeView(symbol: symbol, tint: DevTypeTheme.accent, size: 46, pointSize: 20)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        if let ctaIdentifier { ctaButton.identifier = .init(ctaIdentifier) }
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.alignment = .center
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.alignment = .center
        subtitleLabel.maximumNumberOfLines = 2

        addSubview(badge)
        addSubview(titleLabel)
        addSubview(subtitleLabel)
        addSubview(ctaButton)

        subtitleLabel.dtBindMaxWidth(base: 280)

        // The vertical chain (badge.top … ctaButton.bottom) gives this view its height.
        // Width comes from the `>=`/`<=` edge pairs below: centering alone leaves the
        // width unconstrained, so the view collapsed to 0pt. Subviews still *drew*
        // (AppKit does not clip to bounds) but `hitTest` rejects points outside the
        // view's own bounds — so clicks on the CTA fell through to the table behind it
        // and the button looked dead.
        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: topAnchor),
            badge.centerXAnchor.constraint(equalTo: centerXAnchor),
            badge.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),

            titleLabel.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 12),
            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            subtitleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),

            ctaButton.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 16),
            ctaButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            ctaButton.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            ctaButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            ctaButton.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // `dynamic`: see CapsuleButton.isEnabled.
    override dynamic var isHidden: Bool {
        didSet {
            if isHidden {
                ctaButton.nextKeyView = nil
            }
        }
    }

    /// The call-to-action button when both the empty state and its CTA are visible and
    /// keyboard-focusable, or `nil` when hidden.
    var focusableCTAButton: NSView? {
        guard !isHidden, !ctaButton.isHidden else { return nil }
        return ctaButton
    }

    /// `ctaTitle == nil` hides the call to action. That is the difference between "you have
    /// none yet", which should offer to make one, and "none matched your search", which should
    /// not answer a question the user did not ask.
    func configure(
        title: String,
        subtitle: String,
        ctaTitle: String?,
        target: AnyObject?,
        action: Selector?
    ) {
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        subtitleLabel.isHidden = subtitle.isEmpty
        if let ctaTitle {
            ctaButton.title = ctaTitle
            ctaButton.target = target
            ctaButton.action = action
            ctaButton.isHidden = false
        } else {
            ctaButton.isHidden = true
            ctaButton.nextKeyView = nil
        }
    }
}
