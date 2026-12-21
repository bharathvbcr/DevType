import AppKit
import DevTypeSafety

/// Internal coordinator owning the three-mode floating-panel surface lifecycle:
/// opaque fallback, macOS 26 `NSGlassEffectView` (guarded by `DTSetValueForKeyCatching`),
/// and `NSVisualEffectView` with an optional translucent overlay.
@MainActor
final class PanelSurfaceCoordinator {
    enum SurfaceMode: Equatable { case opaqueFallback, liquidGlass, visualEffect }
    enum CornerRadiusMode: Equatable { case fixed(CGFloat), pill }

    struct Configuration {
        var cornerRadius: CornerRadiusMode
        var material: NSVisualEffectView.Material
        var blendingMode: NSVisualEffectView.BlendingMode
        var prefersLiquidGlass: Bool
        var glassTintProvider: (() -> NSColor)?
        var opaqueBackgroundProvider: () -> NSColor = { DevTypeTheme.cardBackgroundSolid }
        var translucentOverlayProvider: (() -> NSColor?)?
        var borderColorProvider: (ThemeSnapshot, SurfaceMode) -> NSColor?
        var borderWidthProvider: (ThemeSnapshot, SurfaceMode) -> CGFloat = { snapshot, _ in snapshot.borderWidth }
    }

    private weak var host: NSView?
    private weak var contentView: NSView?
    private var configuration: Configuration
    private var glassView: NSView?
    private var visualEffectView: NSVisualEffectView?
    private var overlayView: NSView?
    private var surfaceMode: SurfaceMode = .visualEffect
    private var lastAppliedSnapshot: ThemeSnapshot
    private var lastGlassCornerRadius: CGFloat = -1

    var isUsingLiquidGlass: Bool { glassView != nil }
    var usesVisualEffectBackdrop: Bool { visualEffectView != nil }
    var hasVisualEffectMask: Bool { visualEffectView?.maskImage != nil }

    init(host: NSView, contentView: NSView, configuration: Configuration) {
        self.host = host
        self.contentView = contentView
        self.configuration = configuration
        self.lastAppliedSnapshot = ThemeEngine.shared.snapshot

        host.wantsLayer = true
        host.layer?.masksToBounds = true
        if case .fixed(let radius) = configuration.cornerRadius {
            host.layer?.cornerRadius = radius
        }
        rebuildSurface(for: lastAppliedSnapshot)
    }

    func updateGlassTint(_ provider: @escaping () -> NSColor) {
        configuration.glassTintProvider = provider
        applyAppearance(for: lastAppliedSnapshot)
    }

    func setVisualEffectMaskImage(_ image: NSImage?) { visualEffectView?.maskImage = image }
    func hostDidChangeEffectiveAppearance() { applyAppearance(for: lastAppliedSnapshot) }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastAppliedSnapshot = snapshot
        if snapshot.reduceTransparency != (surfaceMode == .opaqueFallback) {
            rebuildSurface(for: snapshot)
        } else {
            applyAppearance(for: snapshot)
        }
    }

    func hostDidLayout() {
        guard let host else { return }
        if case .pill = configuration.cornerRadius {
            let radius = host.bounds.height / 2
            host.layer?.cornerRadius = radius
            if let glass = glassView, abs(radius - lastGlassCornerRadius) > 0.5 {
                _ = DTSetValueForKeyCatching(glass, NSNumber(value: radius), "cornerRadius")
                lastGlassCornerRadius = radius
            }
        }
        if let glass = glassView, let contentView, contentView.superview === glass {
            contentView.frame = host.bounds
        }
    }

    private func rebuildSurface(for snapshot: ThemeSnapshot) {
        guard let host, let contentView else { return }
        [contentView, glassView, visualEffectView, overlayView].forEach { $0?.removeFromSuperview() }
        glassView = nil
        visualEffectView = nil
        overlayView = nil
        lastGlassCornerRadius = -1

        if snapshot.reduceTransparency {
            surfaceMode = .opaqueFallback
            addPinned(contentView, to: host)
        } else if configuration.prefersLiquidGlass, installLiquidGlass(in: host, contentView: contentView) {
            surfaceMode = .liquidGlass
        } else {
            surfaceMode = .visualEffect
            let effect = NSVisualEffectView()
            effect.material = configuration.material
            effect.blendingMode = configuration.blendingMode
            effect.state = .active
            addPinned(effect, to: host)
            visualEffectView = effect
            if configuration.translucentOverlayProvider != nil {
                let overlay = NSView()
                overlay.wantsLayer = true
                addPinned(overlay, to: host)
                overlayView = overlay
            }
            addPinned(contentView, to: host)
        }
        applyAppearance(for: snapshot)
    }

    private func installLiquidGlass(in host: NSView, contentView: NSView) -> Bool {
        guard #available(macOS 26.0, *),
              let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type else {
            return false
        }
        let glass = glassClass.init(frame: host.bounds)
        _ = DTSetValueForKeyCatching(glass, NSNumber(value: 0), "style")
        let tint = configuration.glassTintProvider?() ?? DevTypeTheme.accent.withAlphaComponent(0.09)
        let radius: CGFloat
        if case .fixed(let fixedRadius) = configuration.cornerRadius {
            radius = fixedRadius
        } else {
            radius = host.bounds.height / 2
        }
        let configured =
            DTSetValueForKeyCatching(glass, NSNumber(value: radius), "cornerRadius")
                && DTSetValueForKeyCatching(glass, tint, "tintColor")
                && DTSetValueForKeyCatching(glass, contentView, "contentView")
        guard configured else { return false }

        addPinned(glass, to: host)
        contentView.translatesAutoresizingMaskIntoConstraints = true
        contentView.frame = host.bounds
        contentView.autoresizingMask = [.width, .height]
        glassView = glass
        lastGlassCornerRadius = radius
        return true
    }

    private func applyAppearance(for snapshot: ThemeSnapshot) {
        guard let host else { return }
        // swiftlint:disable no_raw_layer_cgcolor
        host.dtPerformWithEffectiveAppearance {
            switch surfaceMode {
            case .opaqueFallback:
                host.layer?.backgroundColor = configuration.opaqueBackgroundProvider().cgColor
            case .liquidGlass:
                host.layer?.backgroundColor = nil
                if let glass = glassView, let tint = configuration.glassTintProvider?() {
                    _ = DTSetValueForKeyCatching(glass, tint, "tintColor")
                }
            case .visualEffect:
                host.layer?.backgroundColor = NSColor.clear.cgColor
                overlayView?.layer?.backgroundColor = configuration.translucentOverlayProvider?()?.cgColor
            }
            let borderColor = configuration.borderColorProvider(snapshot, surfaceMode)
            host.layer?.borderColor = borderColor?.cgColor
            host.layer?.borderWidth = borderColor == nil ? 0 : configuration.borderWidthProvider(snapshot, surfaceMode)
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    private func addPinned(_ child: NSView, to parent: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }
}

/// Shared appearance- and theme-reactive surface container for DevType's floating panels
/// (`ActivityStatusHUDPanel`, `InlineSearchPanel`, and `VoiceHUDPanel`).
final class AdaptivePanelContainer: NSView, ThemeReactive {
    let contentView = NSView()
    private var surfaceCoordinator: PanelSurfaceCoordinator?

    var isUsingLiquidGlass: Bool { surfaceCoordinator?.isUsingLiquidGlass ?? false }
    var usesVisualEffectBackdrop: Bool { surfaceCoordinator?.usesVisualEffectBackdrop ?? false }
    var hasVisualEffectMask: Bool { surfaceCoordinator?.hasVisualEffectMask ?? false }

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
        borderWidthProvider: @escaping (ThemeSnapshot) -> CGFloat = { $0.borderWidth }
    ) {
        super.init(frame: .zero)
        surfaceCoordinator = PanelSurfaceCoordinator(
            host: self,
            contentView: contentView,
            configuration: PanelSurfaceCoordinator.Configuration(
                cornerRadius: usesPillCornerRadius ? .pill : .fixed(cornerRadius),
                material: material,
                blendingMode: blendingMode,
                prefersLiquidGlass: prefersLiquidGlass,
                glassTintProvider: glassTintProvider,
                opaqueBackgroundProvider: opaqueBackgroundProvider,
                translucentOverlayProvider: translucentOverlayProvider,
                borderColorProvider: { snapshot, mode in
                    if mode == .liquidGlass && !snapshot.increaseContrast { return nil }
                    return borderColorProvider(snapshot)
                },
                borderWidthProvider: { snapshot, _ in borderWidthProvider(snapshot) }
            )
        )
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateGlassTint(_ provider: @escaping () -> NSColor) { surfaceCoordinator?.updateGlassTint(provider) }
    func setVisualEffectMaskImage(_ image: NSImage?) { surfaceCoordinator?.setVisualEffectMaskImage(image) }
    func applyTheme(_ snapshot: ThemeSnapshot) { surfaceCoordinator?.applyTheme(snapshot) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        surfaceCoordinator?.hostDidChangeEffectiveAppearance()
    }

    override func layout() {
        super.layout()
        surfaceCoordinator?.hostDidLayout()
    }
}
