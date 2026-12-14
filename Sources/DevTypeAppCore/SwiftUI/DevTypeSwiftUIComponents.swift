import AppKit
import SwiftUI

// MARK: - CapsuleButtonStyle

/// Crimson Glass capsule `ButtonStyle` matching AppKit `CapsuleButton` while keeping SwiftUI's
/// declarative `.accessibilityLabel` intact across dynamic title updates.
struct DevTypeCapsuleButtonStyle: ButtonStyle {
    enum Variant {
        case primary
        case secondary
        case destructive
    }

    let variant: Variant
    let fillWidth: Bool
    let controlSize: ControlSize

    init(
        _ variant: Variant = .secondary,
        fillWidth: Bool = false,
        controlSize: ControlSize = .regular
    ) {
        self.variant = variant
        self.fillWidth = fillWidth
        self.controlSize = controlSize
    }

    func makeBody(configuration: Configuration) -> some View {
        DevTypeCapsuleButtonBody(
            configuration: configuration,
            variant: variant,
            fillWidth: fillWidth,
            controlSize: controlSize
        )
    }
}

private struct DevTypeCapsuleButtonBody: View {
    @Environment(\.devTypeThemeSnapshot) private var snapshot
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    let configuration: ButtonStyle.Configuration
    let variant: DevTypeCapsuleButtonStyle.Variant
    let fillWidth: Bool
    let controlSize: ControlSize

    var body: some View {
        let highContrast = snapshot.increaseContrast
        let borderWidth = variant == .primary ? snapshot.strongBorderWidth : snapshot.borderWidth
        let isSmall = controlSize == .small
        let horizontalPadding = snapshot.scaled(isSmall ? 10 : 14)
        let verticalPadding = max(isSmall ? 3 : 5, snapshot.scaled(isSmall ? 3 : 5))
        let minHeight = isSmall ? max(24, snapshot.controlHeight - 6) : snapshot.controlHeight

        configuration.label
            .devTypeFont(isSmall ? .caption : .body, weight: variant == .primary ? .semibold : .medium)
            .underline(variant == .destructive && snapshot.differentiateWithoutColor)
            .foregroundStyle(foregroundColor.opacity(isEnabled ? 1.0 : 0.45))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(
                minWidth: snapshot.scaled(44),
                maxWidth: fillWidth ? .infinity : nil,
                minHeight: minHeight
            )
            .background(backgroundFill(highContrast: highContrast))
            .overlay(
                Capsule()
                    .strokeBorder(
                        strokeColor(highContrast: highContrast),
                        lineWidth: variant == .destructive && snapshot.differentiateWithoutColor
                            ? max(borderWidth, 1.5)
                            : borderWidth
                    )
            )
            .overlay(
                Capsule()
                    .fill(Color.black.opacity(configuration.isPressed && isEnabled ? 0.18 : 0))
            )
            .clipShape(Capsule())
            .shadow(
                color: variant == .primary && isEnabled ? DevTypeSwiftUIColors.accent.opacity(0.42) : .clear,
                radius: 6,
                x: 0,
                y: 1
            )
            .contentShape(Capsule())
            .onHover { hovering in
                isHovering = hovering
            }
            .animation(
                snapshot.reduceMotion ? nil : .easeInOut(duration: 0.12),
                value: isHovering
            )
    }

    private var foregroundColor: Color {
        switch variant {
        case .primary:
            return .white
        case .secondary:
            return DevTypeSwiftUIColors.textPrimary
        case .destructive:
            return DevTypeSwiftUIColors.accentBright
        }
    }

    @ViewBuilder
    private func backgroundFill(highContrast: Bool) -> some View {
        switch variant {
        case .primary:
            if isEnabled {
                LinearGradient(
                    colors: [DevTypeSwiftUIColors.accentBright, DevTypeSwiftUIColors.accentDeep],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                DevTypeSwiftUIColors.accent.opacity(0.30)
            }
        case .secondary:
            DevTypeSwiftUIColors.contrastOverlay(
                isHovering
                    ? (highContrast ? 0.16 : 0.11)
                    : (highContrast ? 0.10 : 0.065)
            )
        case .destructive:
            DevTypeSwiftUIColors.accent.opacity(
                isHovering
                    ? (highContrast ? 0.24 : 0.16)
                    : (highContrast ? 0.16 : 0.09)
            )
        }
    }

    private func strokeColor(highContrast: Bool) -> Color {
        switch variant {
        case .primary:
            if !isEnabled { return .clear }
            return highContrast
                ? Color.white.opacity(0.92)
                : DevTypeSwiftUIColors.accentBright.opacity(0.55)
        case .secondary:
            return DevTypeSwiftUIColors.contrastOverlay(
                isHovering
                    ? (highContrast ? 0.56 : 0.28)
                    : (highContrast ? 0.44 : 0.20)
            )
        case .destructive:
            return DevTypeSwiftUIColors.accent.opacity(
                isHovering
                    ? (highContrast ? 0.88 : 0.55)
                    : (highContrast ? 0.72 : 0.38)
            )
        }
    }
}

/// Label helper pairing an optional leading SF Symbol with button text inside a capsule button.
struct DevTypeCapsuleLabel: View {
    @Environment(\.devTypeThemeSnapshot) private var snapshot

    let title: String
    let symbolName: String?

    init(_ title: String, symbolName: String? = nil) {
        self.title = title
        self.symbolName = symbolName
    }

    var body: some View {
        HStack(spacing: 6) {
            if let symbolName {
                Image(systemName: symbolName)
                    .font(.system(size: snapshot.scaled(12), weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(title)
        }
    }
}

// MARK: - Glass Card

/// Crimson Glass card surface that respects `ThemeSnapshot.reduceTransparency` and
/// `ThemeSnapshot.increaseContrast`.
struct DevTypeGlassCard<Content: View>: View {
    @Environment(\.devTypeThemeSnapshot) private var snapshot

    let tint: Color
    let padding: CGFloat
    let content: () -> Content

    init(
        tint: Color = DevTypeSwiftUIColors.accent.opacity(0.05),
        padding: CGFloat = 14,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.tint = tint
        self.padding = padding
        self.content = content
    }

    var body: some View {
        let radius = DevTypeTheme.Radius.card
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if snapshot.reduceTransparency {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(DevTypeSwiftUIColors.cardBackgroundSolid)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(.ultraThinMaterial)
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(DevTypeSwiftUIColors.cardBackground)
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(tint)
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(DevTypeSwiftUIColors.hairline, lineWidth: snapshot.borderWidth)
            )
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

// MARK: - Brand Header, Icon Badge, Pill Badge

struct DevTypeBrandHeader: View {
    @Environment(\.devTypeThemeSnapshot) private var snapshot

    let title: String
    let subtitle: String?
    let logoSize: CGFloat

    init(title: String, subtitle: String? = nil, logoSize: CGFloat = 36) {
        self.title = title
        self.subtitle = subtitle
        self.logoSize = logoSize
    }

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            if let logo = DevTypeTheme.load3DLogoImage(size: NSSize(width: logoSize, height: logoSize)) {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: logoSize, height: logoSize)
                    .accessibilityHidden(true)
            } else {
                DevTypeIconBadge(
                    symbolName: "command",
                    tint: DevTypeSwiftUIColors.accent,
                    size: logoSize,
                    pointSize: logoSize * 0.45
                )
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .devTypeFont(.title3, weight: .bold)
                    .foregroundStyle(DevTypeSwiftUIColors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .devTypeFont(.caption)
                        .foregroundStyle(DevTypeSwiftUIColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct DevTypeIconBadge: View {
    @Environment(\.devTypeThemeSnapshot) private var snapshot

    let symbolName: String
    let tint: Color
    let size: CGFloat
    let pointSize: CGFloat

    init(
        symbolName: String,
        tint: Color = DevTypeSwiftUIColors.accent,
        size: CGFloat = 32,
        pointSize: CGFloat = 14
    ) {
        self.symbolName = symbolName
        self.tint = tint
        self.size = size
        self.pointSize = pointSize
    }

    var body: some View {
        let scaledSize = max(size, snapshot.scaled(size * 0.85))
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.16))
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.32), lineWidth: snapshot.borderWidth)
            Image(systemName: symbolName)
                .font(.system(size: snapshot.scaled(pointSize), weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: scaledSize, height: scaledSize)
        .accessibilityHidden(true)
    }
}

struct DevTypePillBadge: View {
    @Environment(\.devTypeThemeSnapshot) private var snapshot

    let text: String
    let tint: Color
    let showsDot: Bool

    init(text: String, tint: Color, showsDot: Bool = false) {
        self.text = text
        self.tint = tint
        self.showsDot = showsDot
    }

    var body: some View {
        HStack(spacing: 5) {
            if showsDot {
                if snapshot.differentiateWithoutColor {
                    Image(systemName: "circle.inset.filled")
                        .font(.system(size: snapshot.scaled(9), weight: .bold))
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                } else {
                    Circle()
                        .fill(tint)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
            }
            Text(text)
                .devTypeFont(.caption2, weight: .semibold)
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(tint.opacity(snapshot.increaseContrast ? 0.22 : 0.14))
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(snapshot.increaseContrast ? 0.65 : 0.35), lineWidth: snapshot.borderWidth)
        )
        .clipShape(Capsule())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Adaptive Button Group (ViewThatFits)

/// Automatically switches from horizontal to vertical stacking when text scales to 1.5x
/// Dynamic Type or the window narrows.
struct DevTypeAdaptiveButtonGroup<Content: View>: View {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat
    let alignment: HorizontalAlignment
    let content: () -> Content

    init(
        horizontalSpacing: CGFloat = 8,
        verticalSpacing: CGFloat = 8,
        alignment: HorizontalAlignment = .trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        self.alignment = alignment
        self.content = content
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: horizontalSpacing) {
                content()
            }
            VStack(alignment: alignment, spacing: verticalSpacing) {
                content()
            }
        }
    }
}

// MARK: - AppKit Representables

/// `NSViewRepresentable` wrapper for `ShortcutRecorderView` with focus and accessibility forwarding.
struct ShortcutRecorderRepresentable: NSViewRepresentable {
    @Binding var shortcut: DevTypeShortcut?
    let accessibilityLabel: String
    let allowsModifierOnly: Bool
    let isFocused: Bool
    let onChange: ((DevTypeShortcut?) -> Void)?

    init(
        shortcut: Binding<DevTypeShortcut?>,
        accessibilityLabel: String,
        allowsModifierOnly: Bool = false,
        isFocused: Bool = false,
        onChange: ((DevTypeShortcut?) -> Void)? = nil
    ) {
        self._shortcut = shortcut
        self.accessibilityLabel = accessibilityLabel
        self.allowsModifierOnly = allowsModifierOnly
        self.isFocused = isFocused
        self.onChange = onChange
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> ShortcutRecorderView {
        let recorder = ShortcutRecorderView(
            shortcut: shortcut,
            accessibilityLabel: accessibilityLabel,
            allowsModifierOnly: allowsModifierOnly
        )
        recorder.setAccessibilityLabel(accessibilityLabel)
        recorder.onChange = { [weak coordinator = context.coordinator] newShortcut in
            coordinator?.handleChange(newShortcut)
        }
        return recorder
    }

    func updateNSView(_ nsView: ShortcutRecorderView, context: Context) {
        context.coordinator.parent = self
        if nsView.shortcut != shortcut {
            nsView.setShortcut(shortcut)
        }
        nsView.setAccessibilityLabel(accessibilityLabel)
        if isFocused, let window = nsView.window, window.firstResponder !== nsView {
            window.makeFirstResponder(nsView)
        }
    }

    final class Coordinator {
        var parent: ShortcutRecorderRepresentable

        init(parent: ShortcutRecorderRepresentable) {
            self.parent = parent
        }

        func handleChange(_ newShortcut: DevTypeShortcut?) {
            parent.shortcut = newShortcut
            parent.onChange?(newShortcut)
        }
    }
}

/// Hosts an existing AppKit `NSView` (such as a lazily built `PreferencesPaneViewController` view)
/// inside a SwiftUI container without fighting SwiftUI layout sizing.
struct AppKitPaneRepresentable: NSViewRepresentable {
    let hostedView: NSView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        embed(hostedView, in: container)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if hostedView.superview !== nsView {
            nsView.subviews.forEach { $0.removeFromSuperview() }
            embed(hostedView, in: nsView)
        }
    }

    private func embed(_ child: NSView, in container: NSView) {
        child.removeFromSuperview()
        child.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: container.topAnchor),
            child.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }
}
