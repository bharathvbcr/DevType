import AppKit
import DevTypeSafety

/// Shared appearance- and theme-reactive surface container for DevType's floating panels
/// and sheets.
///
/// Unifies three surface modes and switches between them live without discarding `contentView`
/// subviews when `ThemeSnapshot.reduceTransparency` or `effectiveAppearance` changes:
/// 1. Opaque `cardBackgroundSolid` fallback when Reduce Transparency is enabled.
/// 2. Runtime `NSGlassEffectView` (Liquid Glass) on macOS 26+ when `prefersLiquidGlass` is enabled,
///    guarded by `DTSetValueForKeyCatching` so older SDKs or renamed private keys never abort.
/// 3. `NSVisualEffectView` backdrop with optional translucent overlay and contrast-aware border.
final class AdaptivePanelContainer: NSView, ThemeReactive {
    enum SurfaceMode: Equatable {
        case opaqueFallback
        case liquidGlass
        case translucentMaterial
    }

    let contentView = NSView()

    private let fixedCornerRadius: CGFloat
    private let usesPillCornerRadius: Bool
    private let material: NSVisualEffectView.Material
    private let blendingMode: NSVisualEffectView.BlendingMode
    private let prefersLiquidGlass: Bool
    private let opaqueBackgroundProvider: () -> NSColor
    private let translucentOverlayProvider: (() -> NSColor?)?
    private let borderColorProvider: (ThemeSnapshot, SurfaceMode) -> NSColor?
    private let borderWidthProvider: (ThemeSnapshot) -> CGFloat
    private var glassTintProvider: (() -> NSColor)?

    private var glassView: NSView?
    private var visualEffectView: NSVisualEffectView?
    private var overlayView: NSView?
    private var isOpaqueFallback = false
    private var lastAppliedSnapshot: ThemeSnapshot
    private var lastGlassCornerRadius: CGFloat = -1

    var isUsingLiquidGlass: Bool {
        glassView != nil
    }

    init(
        cornerRadius: CGFloat = DevTypeTheme.Radius.card,
        usesPillCornerRadius: Bool = false,
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        prefersLiquidGlass: Bool = false,
        glassTintProvider: (() -> NSColor)? = nil,
        opaqueBackgroundProvider: @escaping () -> NSColor = { DevTypeTheme.cardBackgroundSolid },
        translucentOverlayProvider: (() -> NSColor?)? = nil,
        borderColorProvider: @escaping (ThemeSnapshot) -> NSColor? = { _ in DevTypeTheme.hairline },
        borderWidthProvider: @escaping (ThemeSnapshot) -> CGFloat = { $0.borderWidth },
        surfaceBorderColorProvider: ((ThemeSnapshot, SurfaceMode) -> NSColor?)? = nil
    ) {
        self.fixedCornerRadius = cornerRadius
        self.usesPillCornerRadius = usesPillCornerRadius
        self.material = material
        self.blendingMode = blendingMode
        self.prefersLiquidGlass = prefersLiquidGlass
        self.glassTintProvider = glassTintProvider
        self.opaqueBackgroundProvider = opaqueBackgroundProvider
        self.translucentOverlayProvider = translucentOverlayProvider
        self.borderColorProvider = surfaceBorderColorProvider ?? { snapshot, _ in
            borderColorProvider(snapshot)
        }
        self.borderWidthProvider = borderWidthProvider
        self.lastAppliedSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = true
        if !usesPillCornerRadius {
            layer?.cornerRadius = cornerRadius
        }

        rebuildSurface(for: lastAppliedSnapshot)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func glassBorderColor(
        for snapshot: ThemeSnapshot,
        mode: SurfaceMode,
        showsBorder: Bool = true
    ) -> NSColor? {
        guard showsBorder else { return nil }
        switch mode {
        case .opaqueFallback:
            return DevTypeTheme.accent.withAlphaComponent(snapshot.increaseContrast ? 0.65 : 0.45)
        case .liquidGlass:
            return DevTypeTheme.accent.withAlphaComponent(0.55)
        case .translucentMaterial:
            return DevTypeTheme.accent.withAlphaComponent(snapshot.increaseContrast ? 0.48 : 0.26)
        }
    }

    static func glass(
        cornerRadius: CGFloat = DevTypeTheme.Radius.panel,
        tint: NSColor = DevTypeTheme.accent.withAlphaComponent(0.10),
        material: NSVisualEffectView.Material = .popover,
        blending: NSVisualEffectView.BlendingMode = .behindWindow,
        showsBorder: Bool = true
    ) -> AdaptivePanelContainer {
        AdaptivePanelContainer(
            cornerRadius: cornerRadius,
            material: material,
            blendingMode: blending,
            prefersLiquidGlass: true,
            glassTintProvider: { tint },
            translucentOverlayProvider: { tint },
            surfaceBorderColorProvider: { snapshot, mode in
                glassBorderColor(for: snapshot, mode: mode, showsBorder: showsBorder)
            }
        )
    }

    func updateGlassTint(_ provider: @escaping () -> NSColor) {
        glassTintProvider = provider
        applyAppearance(for: lastAppliedSnapshot)
    }

    func setVisualEffectMaskImage(_ image: NSImage?) {
        visualEffectView?.maskImage = image
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastAppliedSnapshot = snapshot
        if snapshot.reduceTransparency != isOpaqueFallback {
            rebuildSurface(for: snapshot)
        } else {
            applyAppearance(for: snapshot)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(for: lastAppliedSnapshot)
    }

    override func layout() {
        super.layout()
        if usesPillCornerRadius {
            let radius = bounds.height / 2
            layer?.cornerRadius = radius
            if let glass = glassView, abs(radius - lastGlassCornerRadius) > 0.5 {
                _ = DTSetValueForKeyCatching(glass, NSNumber(value: radius), "cornerRadius")
                lastGlassCornerRadius = radius
            }
        }
        if let glass = glassView, contentView.superview === glass {
            contentView.frame = bounds
        }
    }

    private func rebuildSurface(for snapshot: ThemeSnapshot) {
        contentView.removeFromSuperview()
        glassView?.removeFromSuperview()
        glassView = nil
        visualEffectView?.removeFromSuperview()
        visualEffectView = nil
        overlayView?.removeFromSuperview()
        overlayView = nil
        lastGlassCornerRadius = -1

        if snapshot.reduceTransparency {
            isOpaqueFallback = true
            contentView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(contentView)
            NSLayoutConstraint.activate(pin(contentView, to: self))
            applyAppearance(for: snapshot)
            return
        }

        isOpaqueFallback = false

        if prefersLiquidGlass, installLiquidGlass() {
            applyAppearance(for: snapshot)
            return
        }

        let effect = NSVisualEffectView()
        effect.material = material
        effect.blendingMode = blendingMode
        effect.state = .active
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)
        visualEffectView = effect

        let overlay = NSView()
        overlay.wantsLayer = true
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        overlayView = overlay

        contentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentView)

        NSLayoutConstraint.activate(
            pin(effect, to: self) + pin(overlay, to: self) + pin(contentView, to: self)
        )
        applyAppearance(for: snapshot)
    }

    private func installLiquidGlass() -> Bool {
        guard #available(macOS 26.0, *),
              let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type else {
            return false
        }
        let glass = glassClass.init(frame: bounds)
        _ = DTSetValueForKeyCatching(glass, NSNumber(value: 0), "style")
        let tint = glassTintProvider?() ?? DevTypeTheme.accent.withAlphaComponent(0.09)
        let radius = usesPillCornerRadius ? bounds.height / 2 : fixedCornerRadius
        let configured =
            DTSetValueForKeyCatching(glass, NSNumber(value: radius), "cornerRadius")
            && DTSetValueForKeyCatching(glass, tint, "tintColor")
            && DTSetValueForKeyCatching(glass, contentView, "contentView")
        guard configured else { return false }

        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate(pin(glass, to: self))
        contentView.translatesAutoresizingMaskIntoConstraints = true
        contentView.frame = bounds
        contentView.autoresizingMask = [.width, .height]
        glassView = glass
        lastGlassCornerRadius = radius
        return true
    }

    private func applyAppearance(for snapshot: ThemeSnapshot) {
        dtPerformWithEffectiveAppearance {
            if isOpaqueFallback {
                layer?.backgroundColor = opaqueBackgroundProvider().cgColor
                let borderColor = borderColorProvider(snapshot, .opaqueFallback)
                layer?.borderColor = borderColor?.cgColor
                layer?.borderWidth = borderColor == nil ? 0 : borderWidthProvider(snapshot)
            } else if let glass = glassView {
                layer?.backgroundColor = nil
                if let tint = glassTintProvider?() {
                    _ = DTSetValueForKeyCatching(glass, tint, "tintColor")
                }
                if snapshot.increaseContrast, let borderColor = borderColorProvider(snapshot, .liquidGlass) {
                    layer?.borderColor = borderColor.cgColor
                    layer?.borderWidth = borderWidthProvider(snapshot)
                } else {
                    layer?.borderColor = nil
                    layer?.borderWidth = 0
                }
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                overlayView?.layer?.backgroundColor = translucentOverlayProvider?()?.cgColor
                let borderColor = borderColorProvider(snapshot, .translucentMaterial)
                layer?.borderColor = borderColor?.cgColor
                layer?.borderWidth = borderColor == nil ? 0 : borderWidthProvider(snapshot)
            }
        }
    }

    private func pin(_ child: NSView, to parent: NSView) -> [NSLayoutConstraint] {
        [
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ]
    }
}
