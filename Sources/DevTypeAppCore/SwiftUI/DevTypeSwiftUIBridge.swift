import AppKit
import SwiftUI

// MARK: - Reactive Theme Bridge

/// Bridges `ThemeEngine` and its `ThemeSnapshot` into SwiftUI's `ObservableObject` system.
///
/// Registers weakly with `ThemeEngine` so SwiftUI views react live to text-scale, contrast,
/// reduced-transparency, reduced-motion, and differentiate-without-color changes without
/// duplicating `NSWorkspace` display-option observers.
@MainActor
final class DevTypeThemeStore: ObservableObject, ThemeReactive {
    static let shared = DevTypeThemeStore()

    @Published private(set) var snapshot: ThemeSnapshot

    init(engine: ThemeEngine = .shared) {
        self.snapshot = engine.snapshot
        engine.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        self.snapshot = snapshot
    }
}

// MARK: - ThemeSnapshot SwiftUI Typography

extension ThemeSnapshot {
    /// Resolves a scaled SwiftUI `Font` for a semantic `DevTypeTextStyle`, weight, and family.
    func swiftUIFont(
        for style: DevTypeTextStyle,
        weight: Font.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> Font {
        let pointSize = (style.basePointSize * textScale * 2).rounded() / 2
        let design: Font.Design = family == .monospaced ? .monospaced : .default
        let base = Font.system(size: pointSize, weight: weight, design: design)
        if family == .monospacedDigit {
            return base.monospacedDigit()
        }
        return base
    }
}

// MARK: - SwiftUI Environment Values

private struct DevTypeThemeSnapshotKey: EnvironmentKey {
    static let defaultValue: ThemeSnapshot = ThemeEngine.currentSnapshot
}

private struct DevTypeLocalizationKey: EnvironmentKey {
    static let defaultValue: LocalizationManager = .shared
}

private struct DevTypeAccessibilityAnnouncerKey: EnvironmentKey {
    static let defaultValue: (String, NSAccessibilityPriorityLevel) -> Void = { message, priority in
        DevTypeAccessibility.announce(message, priority: priority)
    }
}

extension EnvironmentValues {
    var devTypeThemeSnapshot: ThemeSnapshot {
        get { self[DevTypeThemeSnapshotKey.self] }
        set { self[DevTypeThemeSnapshotKey.self] = newValue }
    }

    var devTypeLocalization: LocalizationManager {
        get { self[DevTypeLocalizationKey.self] }
        set { self[DevTypeLocalizationKey.self] = newValue }
    }

    var devTypeAccessibilityAnnouncer: (String, NSAccessibilityPriorityLevel) -> Void {
        get { self[DevTypeAccessibilityAnnouncerKey.self] }
        set { self[DevTypeAccessibilityAnnouncerKey.self] = newValue }
    }
}

// MARK: - Dynamic Crimson Glass Color Bridge

/// SwiftUI `Color` tokens bridged from `DevTypeTheme`'s appearance-dynamic `NSColor`s.
enum DevTypeSwiftUIColors {
    static func color(_ nsColor: NSColor) -> Color {
        Color(nsColor: nsColor)
    }

    static func contrastOverlay(_ alpha: CGFloat) -> Color {
        Color(nsColor: DevTypeTheme.contrastOverlay(alpha))
    }

    static var accent: Color { Color(nsColor: DevTypeTheme.accent) }
    static var accentBright: Color { Color(nsColor: DevTypeTheme.accentBright) }
    static var accentDeep: Color { Color(nsColor: DevTypeTheme.accentDeep) }
    static var accentMid: Color { Color(nsColor: DevTypeTheme.accentMid) }

    static var windowBackground: Color { Color(nsColor: DevTypeTheme.windowBackground) }
    static var cardBackground: Color { Color(nsColor: DevTypeTheme.cardBackground) }
    static var cardBackgroundSolid: Color { Color(nsColor: DevTypeTheme.cardBackgroundSolid) }
    static var hairline: Color { Color(nsColor: DevTypeTheme.hairline) }

    static var editorWellBackground: Color { Color(nsColor: DevTypeTheme.editorWellBackground) }
    static var editorWellBackgroundStrong: Color { Color(nsColor: DevTypeTheme.editorWellBackgroundStrong) }
    static var subtleControlFill: Color { Color(nsColor: DevTypeTheme.subtleControlFill) }
    static var subtleControlFillHover: Color { Color(nsColor: DevTypeTheme.subtleControlFillHover) }
    static var subtleControlBorder: Color { Color(nsColor: DevTypeTheme.subtleControlBorder) }
    static var rowSeparator: Color { Color(nsColor: DevTypeTheme.rowSeparator) }

    static var textPrimary: Color { Color(nsColor: DevTypeTheme.textPrimary) }
    static var textSecondary: Color { Color(nsColor: DevTypeTheme.textSecondary) }
    static var textTertiary: Color { Color(nsColor: DevTypeTheme.textTertiary) }

    static var statusGreen: Color { Color(nsColor: DevTypeTheme.statusGreen) }
    static var statusOrange: Color { Color(nsColor: DevTypeTheme.statusOrange) }
    static var statusGray: Color { Color(nsColor: DevTypeTheme.statusGray) }
    static var statusBlue: Color { Color(nsColor: DevTypeTheme.statusBlue) }
    static var statusPurple: Color { Color(nsColor: DevTypeTheme.statusPurple) }
}

// MARK: - View Modifiers & Root Wrapper

private struct DevTypeFontModifier: ViewModifier {
    @Environment(\.devTypeThemeSnapshot) private var snapshot

    let style: DevTypeTextStyle
    let weight: Font.Weight
    let family: DevTypeFontFamily

    func body(content: Content) -> some View {
        content.font(snapshot.swiftUIFont(for: style, weight: weight, family: family))
    }
}

extension View {
    /// Applies a theme-reactive semantic font scaled by `ThemeSnapshot.textScale`.
    func devTypeFont(
        _ style: DevTypeTextStyle,
        weight: Font.Weight = .regular,
        family: DevTypeFontFamily = .system
    ) -> some View {
        modifier(DevTypeFontModifier(style: style, weight: weight, family: family))
    }
}

/// Root container injected by `NSHostingController` hosts so every SwiftUI hierarchy reacts
/// live to `ThemeEngine`, `LocalizationManager`, and `DevTypeAccessibility` updates.
struct DevTypeEnvironmentRoot<Content: View>: View {
    @ObservedObject private var themeStore: DevTypeThemeStore
    @ObservedObject private var localization: LocalizationManager
    private let announcer: (String, NSAccessibilityPriorityLevel) -> Void
    private let content: () -> Content

    init(
        themeStore: DevTypeThemeStore = .shared,
        localization: LocalizationManager = .shared,
        announcer: @escaping (String, NSAccessibilityPriorityLevel) -> Void = { message, priority in
            DevTypeAccessibility.announce(message, priority: priority)
        },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.themeStore = themeStore
        self.localization = localization
        self.announcer = announcer
        self.content = content
    }

    var body: some View {
        content()
            .environment(\.devTypeThemeSnapshot, themeStore.snapshot)
            .environment(\.devTypeLocalization, localization)
            .environment(\.devTypeAccessibilityAnnouncer, announcer)
            .environmentObject(themeStore)
            .environmentObject(localization)
    }
}
