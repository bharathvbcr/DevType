import AppKit

/// Reusable recessed container for `NSTableView` lists inside modal sheets and panels.
///
/// Subclasses `ThemedSurfaceView`, registers with `ThemeEngine` on initialization so its border
/// scales automatically with `ThemeEngine.currentSnapshot.borderWidth` under Increase Contrast,
/// and draws a shared `DevTypeFocusRing` overlay whenever its hosted `NSTableView` is first
/// responder in a key window.
final class ThemeReactiveTableWellView: ThemedSurfaceView {
    private final class FocusRingOverlayView: NSView {
        weak var owner: ThemeReactiveTableWellView?
        private let focusRing: DevTypeFocusRing

        init(focusRing: DevTypeFocusRing) {
            self.focusRing = focusRing
            super.init(frame: .zero)
            wantsLayer = true
            translatesAutoresizingMaskIntoConstraints = false
            dtSetAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var isOpaque: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard let owner, let target = owner.hostedTableView else { return }
            DevTypeTheme.drawFocusRing(
                for: target,
                in: bounds,
                cornerRadius: owner.focusRingCornerRadius,
                policy: focusRing
            )
        }
    }

    /// Hosted table whose first-responder state drives the container's focus ring.
    weak var hostedTableView: NSTableView? {
        didSet {
            refreshFocusRingDisplay()
        }
    }

    var focusRingCornerRadius: CGFloat {
        didSet {
            layer?.cornerRadius = focusRingCornerRadius
            focusRingOverlay.needsDisplay = true
        }
    }

    private let focusRing: DevTypeFocusRing
    private let focusRingOverlay: FocusRingOverlayView
    private var firstResponderObservation: NSKeyValueObservation?

    /// True when the container is currently rendering a focus ring for `hostedTableView`.
    var isShowingFocusRing: Bool {
        guard let hostedTableView else { return false }
        return focusRing.shouldDraw(for: hostedTableView)
    }

    override var needsDisplay: Bool {
        didSet {
            if needsDisplay {
                focusRingOverlay.needsDisplay = true
            }
        }
    }

    init(
        frame frameRect: NSRect = .zero,
        tableView: NSTableView? = nil,
        cornerRadius: CGFloat = DevTypeTheme.Radius.control,
        borderScale: CGFloat = 1.0,
        requiresFullKeyboardAccess: Bool = false
    ) {
        let focusRing = DevTypeFocusRing(requiresFullKeyboardAccess: requiresFullKeyboardAccess)
        self.focusRing = focusRing
        self.focusRingOverlay = FocusRingOverlayView(focusRing: focusRing)
        self.focusRingCornerRadius = cornerRadius
        self.hostedTableView = tableView
        super.init(frame: frameRect)

        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = cornerRadius
        backgroundColorProvider = { DevTypeTheme.editorWellBackground }
        borderColorProvider = { DevTypeTheme.subtleControlBorder }
        borderWidthProvider = {
            borderScale * ThemeEngine.currentSnapshot.borderWidth
        }

        focusRingOverlay.owner = self
        addSubview(focusRingOverlay)
        NSLayoutConstraint.activate([
            focusRingOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            focusRingOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            focusRingOverlay.topAnchor.constraint(equalTo: topAnchor),
            focusRingOverlay.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        startObservingDisplayOptions()
        applyThemeColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        firstResponderObservation?.invalidate()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview !== focusRingOverlay, focusRingOverlay.superview === self {
            super.addSubview(focusRingOverlay, positioned: .above, relativeTo: nil)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
        observeFirstResponder(in: window)
        refreshFocusRingDisplay()
    }

    override func applyTheme(_ snapshot: ThemeSnapshot) {
        super.applyTheme(snapshot)
        focusRingOverlay.needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        focusRingOverlay.needsDisplay = true
    }

    /// Forces the focus-ring overlay to re-evaluate and redraw on the next display pass.
    func refreshFocusRingDisplay() {
        focusRingOverlay.needsDisplay = true
        needsDisplay = true
    }

    private func observeFirstResponder(in window: NSWindow?) {
        firstResponderObservation?.invalidate()
        firstResponderObservation = nil
        guard let window else { return }
        firstResponderObservation = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self] _, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.refreshFocusRingDisplay()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.refreshFocusRingDisplay()
                    }
                }
            }
        }
    }
}
