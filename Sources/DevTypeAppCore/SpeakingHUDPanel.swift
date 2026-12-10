import AppKit
import DevTypeSafety
import ExpanderEngine
import QuartzCore

/// Playback state rendered by `SpeakingHUDPanel`, isolated from dictation state.
public enum SpeakingHUDState: Equatable, Sendable {
    case idle
    case speaking(preview: String? = nil)
    case paused(preview: String? = nil)

    public var isActive: Bool {
        switch self {
        case .idle:
            return false
        case .speaking, .paused:
            return true
        }
    }

    public var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    public var preview: String? {
        switch self {
        case .idle:
            return nil
        case .speaking(let preview), .paused(let preview):
            guard let trimmed = preview?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
    }
}

/// Injected playback control callbacks for `SpeakingHUDPanel`.
public struct SpeakingHUDCallbacks {
    public var onTogglePauseResume: (() -> Void)?
    public var onStop: (() -> Void)?

    public init(
        onTogglePauseResume: (() -> Void)? = nil,
        onStop: (() -> Void)? = nil
    ) {
        self.onTogglePauseResume = onTogglePauseResume
        self.onStop = onStop
    }
}

/// Compact floating speech-playback pill: Liquid Glass on macOS 26+, material fallback below.
/// Non-activating — never steals key or main window focus from the frontmost app.
@MainActor
public final class SpeakingHUDPanel: NSPanel {
    public static let shared = SpeakingHUDPanel()

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    /// Longest preview text laid out inside the pill.
    public static let previewLimit = 60

    static let panelWidth: CGFloat = 296
    static let compactHeight: CGFloat = 44
    static let previewHeight: CGFloat = 58
    static let fadeDuration: TimeInterval = 0.14

    /// Top-right geometry reserved by `ToastPanel` (`ToastPanel.swift:L136, L294-L299`):
    /// 380×64 inset 16pt from the right edge and 12pt below the menu bar.
    static let toastReservedWidth: CGFloat = 380
    static let toastReservedHeight: CGFloat = 64
    static let edgeMargin: CGFloat = 16
    static let toastTopMargin: CGFloat = 12
    static let toastVerticalGap: CGFloat = 10

    public var callbacks: SpeakingHUDCallbacks
    public var onStateChanged: ((SpeakingHUDState) -> Void)?
    public private(set) var currentState: SpeakingHUDState = .idle

    public var isPlaybackActive: Bool {
        currentState.isActive
    }

    private let surfaceView: SpeakingHUDGlassView
    private let speakerImageView: NSImageView
    private let statusLabel: NSTextField
    private let previewLabel: NSTextField
    private var pauseResumeButton: NSButton!
    private var stopButton: NSButton!
    private var usesRealGlass = false

    public convenience init() {
        self.init(callbacks: SpeakingHUDCallbacks())
    }

    public init(callbacks: SpeakingHUDCallbacks = SpeakingHUDCallbacks()) {
        let loc = LocalizationManager.shared
        self.callbacks = callbacks
        self.surfaceView = SpeakingHUDGlassView()

        let speakerIcon = DevTypeTheme.tintedSymbol(
            "speaker.wave.2.fill",
            size: 14,
            weight: .semibold,
            color: DevTypeTheme.accent
        )
        self.speakerImageView = NSImageView(image: speakerIcon ?? NSImage())
        self.speakerImageView.translatesAutoresizingMaskIntoConstraints = false
        self.speakerImageView.setContentHuggingPriority(.required, for: .horizontal)
        self.speakerImageView.setAccessibilityElement(false)

        self.statusLabel = DevTypeTheme.makeLabel(
            loc.s("speaking.hud.status.speaking"),
            font: DevTypeTheme.font(12, .semibold),
            color: DevTypeTheme.textPrimary
        )
        self.statusLabel.maximumNumberOfLines = 1
        self.statusLabel.lineBreakMode = .byTruncatingTail
        self.statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        self.previewLabel = DevTypeTheme.makeLabel(
            "",
            font: DevTypeTheme.font(11, .regular),
            color: DevTypeTheme.textSecondary
        )
        self.previewLabel.maximumNumberOfLines = 1
        self.previewLabel.lineBreakMode = .byTruncatingTail
        self.previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.previewLabel.isHidden = true

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.compactHeight),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )

        DevTypeTheme.styleFloatingPanel(self)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = true
        usesRealGlass = surfaceView.isUsingLiquidGlass
        hasShadow = !usesRealGlass

        let panelTitle = loc.s("speaking.hud.ax.title")
        setAccessibilityTitle(panelTitle)
        setAccessibilityLabel(panelTitle)

        setupLayout()
        observeDisplayOptions()
    }

    private func setupLayout() {
        let loc = LocalizationManager.shared
        contentView = surfaceView

        let rootStack = NSStackView()
        rootStack.orientation = .horizontal
        rootStack.alignment = .centerY
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        surfaceView.contentHost.addSubview(rootStack)

        let textStack = NSStackView(views: [statusLabel, previewLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pauseResumeButton = makeControlButton(
            symbol: "pause.fill",
            tint: DevTypeTheme.textPrimary,
            title: loc.s("speaking.hud.pause"),
            action: #selector(handlePauseResumeClicked)
        )
        stopButton = makeControlButton(
            symbol: "stop.fill",
            tint: DevTypeTheme.accent,
            title: loc.s("speaking.hud.stop"),
            action: #selector(handleStopClicked)
        )

        let controlsStack = NSStackView(views: [pauseResumeButton, stopButton])
        controlsStack.orientation = .horizontal
        controlsStack.alignment = .centerY
        controlsStack.spacing = 4
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.setContentHuggingPriority(.required, for: .horizontal)

        rootStack.addArrangedSubview(speakerImageView)
        rootStack.addArrangedSubview(textStack)
        rootStack.addArrangedSubview(controlsStack)

        NSLayoutConstraint.activate([
            speakerImageView.widthAnchor.constraint(equalToConstant: 18),
            speakerImageView.heightAnchor.constraint(equalToConstant: 18),
            rootStack.leadingAnchor.constraint(equalTo: surfaceView.contentHost.leadingAnchor, constant: 14),
            rootStack.trailingAnchor.constraint(equalTo: surfaceView.contentHost.trailingAnchor, constant: -12),
            rootStack.centerYAnchor.constraint(equalTo: surfaceView.contentHost.centerYAnchor),
            rootStack.topAnchor.constraint(greaterThanOrEqualTo: surfaceView.contentHost.topAnchor, constant: 8),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: surfaceView.contentHost.bottomAnchor, constant: -8)
        ])
    }

    private func makeControlButton(
        symbol: String,
        tint: NSColor,
        title: String,
        action: Selector
    ) -> NSButton {
        let btn = NSButton(
            image: DevTypeTheme.tintedSymbol(symbol, size: 11.5, weight: .semibold, color: tint) ?? NSImage(),
            target: self,
            action: action
        )
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.toolTip = title
        btn.setAccessibilityRole(.button)
        btn.setAccessibilityLabel(title)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.widthAnchor.constraint(equalToConstant: 24).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return btn
    }

    private func observeDisplayOptions() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleAccessibilityDisplayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
    }

    @objc private func handleAccessibilityDisplayOptionsChanged() {
        surfaceView.refreshDisplayOptions()
        usesRealGlass = surfaceView.isUsingLiquidGlass
        hasShadow = !usesRealGlass
    }

    // MARK: - Public API

    /// Shows or updates the panel with optional updated playback callbacks.
    public func show(state: SpeakingHUDState, callbacks: SpeakingHUDCallbacks? = nil) {
        if let callbacks {
            self.callbacks = callbacks
        }
        updateState(state)
    }

    /// Updates the rendered playback state, showing or hiding the panel as needed.
    public func updateState(_ state: SpeakingHUDState) {
        guard state.isActive else {
            hide()
            return
        }

        let previousState = currentState
        currentState = state
        applyVisualState(state)
        showOnScreen(hasPreview: state.preview != nil)

        if previousState != state {
            let loc = LocalizationManager.shared
            let announcementKey = state.isPaused
                ? "speaking.hud.status.paused"
                : "speaking.hud.status.speaking"
            DevTypeAccessibility.announce(loc.s(announcementKey))
            onStateChanged?(state)
        }
    }

    /// Stops playback via the injected callback and dismisses the panel cleanly.
    public func stopPlayback() {
        let stopHandler = callbacks.onStop
        let wasActive = currentState.isActive
        hide()
        if wasActive {
            DevTypeAccessibility.announce(LocalizationManager.shared.s("speaking.hud.stop"))
        }
        stopHandler?()
    }

    /// Dismisses the panel without triggering the stop callback.
    public func hide() {
        let wasActive = currentState.isActive
        currentState = .idle
        orderOut(nil)
        alphaValue = 1
        if wasActive {
            onStateChanged?(.idle)
        }
    }

    /// Re-applies localized strings after a runtime language switch.
    public func refreshLocalization() {
        let loc = LocalizationManager.shared
        let panelTitle = loc.s("speaking.hud.ax.title")
        setAccessibilityTitle(panelTitle)
        setAccessibilityLabel(panelTitle)
        if currentState.isActive {
            applyVisualState(currentState)
        } else {
            statusLabel.stringValue = loc.s("speaking.hud.status.speaking")
            pauseResumeButton.toolTip = loc.s("speaking.hud.pause")
            pauseResumeButton.setAccessibilityLabel(loc.s("speaking.hud.pause"))
            stopButton.toolTip = loc.s("speaking.hud.stop")
            stopButton.setAccessibilityLabel(loc.s("speaking.hud.stop"))
        }
    }

    // MARK: - Actions

    @objc private func handlePauseResumeClicked() {
        guard currentState.isActive else { return }
        let nextState: SpeakingHUDState = currentState.isPaused
            ? .speaking(preview: currentState.preview)
            : .paused(preview: currentState.preview)
        updateState(nextState)
        callbacks.onTogglePauseResume?()
    }

    @objc private func handleStopClicked() {
        stopPlayback()
    }

    // MARK: - Visual State & Placement

    private func applyVisualState(_ state: SpeakingHUDState) {
        let loc = LocalizationManager.shared
        let paused = state.isPaused

        speakerImageView.image = DevTypeTheme.tintedSymbol(
            paused ? "speaker.fill" : "speaker.wave.2.fill",
            size: 14,
            weight: .semibold,
            color: paused ? DevTypeTheme.textSecondary : DevTypeTheme.accent
        )
        statusLabel.stringValue = loc.s(
            paused ? "speaking.hud.status.paused" : "speaking.hud.status.speaking"
        )
        statusLabel.textColor = paused ? DevTypeTheme.textSecondary : DevTypeTheme.textPrimary

        if let preview = state.preview {
            previewLabel.stringValue = Self.clampedPreview(preview)
            previewLabel.isHidden = false
        } else {
            previewLabel.stringValue = ""
            previewLabel.isHidden = true
        }

        let toggleTitle = loc.s(paused ? "speaking.hud.resume" : "speaking.hud.pause")
        pauseResumeButton.image = DevTypeTheme.tintedSymbol(
            paused ? "play.fill" : "pause.fill",
            size: 11.5,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        pauseResumeButton.toolTip = toggleTitle
        pauseResumeButton.setAccessibilityLabel(toggleTitle)

        let stopTitle = loc.s("speaking.hud.stop")
        stopButton.image = DevTypeTheme.tintedSymbol(
            "stop.fill",
            size: 11.5,
            weight: .semibold,
            color: DevTypeTheme.accent
        )
        stopButton.toolTip = stopTitle
        stopButton.setAccessibilityLabel(stopTitle)

        surfaceView.setActive(!paused)
    }

    static func clampedPreview(_ text: String) -> String {
        text.count > previewLimit ? String(text.prefix(previewLimit)) + "…" : text
    }

    /// Returns the top-right screen band reserved by `ToastPanel`.
    public static func toastReservedRect(in visibleFrame: NSRect) -> NSRect {
        NSRect(
            x: visibleFrame.maxX - toastReservedWidth - edgeMargin,
            y: visibleFrame.maxY - toastReservedHeight - toastTopMargin,
            width: toastReservedWidth,
            height: toastReservedHeight
        )
    }

    /// Computes the top-right placement origin below `ToastPanel`'s reserved band so transient
    /// toasts and the interactive speaking pill never overlap.
    public static func placementOrigin(in visibleFrame: NSRect, panelSize: NSSize) -> NSPoint {
        let toastRect = toastReservedRect(in: visibleFrame)
        let x = max(
            visibleFrame.minX + edgeMargin,
            visibleFrame.maxX - panelSize.width - edgeMargin
        )
        let belowToastY = toastRect.minY - toastVerticalGap - panelSize.height
        let y = max(visibleFrame.minY + toastTopMargin, belowToastY)
        return NSPoint(x: x, y: y)
    }

    private func screenForPlacement() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func showOnScreen(hasPreview: Bool) {
        let targetSize = NSSize(
            width: Self.panelWidth,
            height: hasPreview ? Self.previewHeight : Self.compactHeight
        )

        if let screen = screenForPlacement() {
            let origin = Self.placementOrigin(in: screen.visibleFrame, panelSize: targetSize)
            let targetFrame = NSRect(origin: origin, size: targetSize)
            if !isVisible || DevTypeAccessibility.reduceMotion {
                setFrame(targetFrame, display: true)
            } else if frame != targetFrame {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.fadeDuration
                    context.allowsImplicitAnimation = true
                    self.animator().setFrame(targetFrame, display: true)
                }
            }
        } else if frame.size != targetSize {
            setContentSize(targetSize)
        }

        if !isVisible {
            if DevTypeAccessibility.reduceMotion {
                alphaValue = 1
                WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(self), context: "SpeakingHUD")
            } else {
                alphaValue = 0
                WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(self), context: "SpeakingHUD")
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.fadeDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.animator().alphaValue = 1
                }
            }
        } else {
            alphaValue = 1
            WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(self), context: "SpeakingHUD")
        }
    }
}

// MARK: - Liquid Glass / Material Fallback Pill Surface

/// Pill surface matching `VoiceHUDPanel`'s Liquid Glass (macOS 26+), `NSVisualEffectView`
/// fallback, Reduce Transparency solid fill, and Increase Contrast rim.
final class SpeakingHUDGlassView: NSView {
    let contentHost = NSView()

    private(set) var isUsingLiquidGlass = false

    private static let maxCornerRadius: CGFloat = 22

    private var glassSurface: NSView?
    private var visualEffectView: NSVisualEffectView?
    private var solidBackground: NSView?
    private let rimLayer = CAShapeLayer()
    private var isActive = true
    private var builtWithReduceTransparency = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setupSurface()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setActive(_ active: Bool) {
        isActive = active
        applyAccentState()
    }

    func refreshDisplayOptions() {
        let reduceTransparency = DevTypeAccessibility.reduceTransparency
        if reduceTransparency != builtWithReduceTransparency {
            rebuildSurface()
        } else {
            updateColorsAndRim()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColorsAndRim()
    }

    override func layout() {
        super.layout()
        let cornerRadius = min(bounds.height / 2, Self.maxCornerRadius)
        layer?.cornerRadius = cornerRadius
        if isUsingLiquidGlass, let glassSurface {
            _ = DTSetValueForKeyCatching(glassSurface, cornerRadius, "cornerRadius")
        } else {
            let inset = rimLayer.lineWidth / 2
            let rimRect = bounds.insetBy(dx: inset, dy: inset)
            rimLayer.frame = bounds
            rimLayer.path = CGPath(
                roundedRect: rimRect,
                cornerWidth: max(0, cornerRadius - inset),
                cornerHeight: max(0, cornerRadius - inset),
                transform: nil
            )
        }
    }

    private func rebuildSurface() {
        contentHost.removeFromSuperview()
        glassSurface?.removeFromSuperview()
        visualEffectView?.removeFromSuperview()
        solidBackground?.removeFromSuperview()
        rimLayer.removeFromSuperlayer()

        glassSurface = nil
        visualEffectView = nil
        solidBackground = nil
        isUsingLiquidGlass = false

        setupSurface()
        needsLayout = true
    }

    private func setupSurface() {
        builtWithReduceTransparency = DevTypeAccessibility.reduceTransparency
        if builtWithReduceTransparency {
            let solid = NSView()
            solid.wantsLayer = true
            solid.layer?.backgroundColor = DevTypeTheme.cardBackgroundSolid.cgColor
            solid.translatesAutoresizingMaskIntoConstraints = false
            addSubview(solid)
            contentHost.translatesAutoresizingMaskIntoConstraints = false
            solid.addSubview(contentHost)
            solidBackground = solid
            NSLayoutConstraint.activate(pin(solid, to: self) + pin(contentHost, to: solid))
            installRim(on: self)
            applyAccentState()
            return
        }

        if installLiquidGlass() {
            isUsingLiquidGlass = true
            applyAccentState()
            return
        }

        installVisualEffectFallback()
        applyAccentState()
    }

    private func installLiquidGlass() -> Bool {
        guard #available(macOS 26.0, *),
              let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type else {
            return false
        }
        let glass = glassClass.init(frame: bounds)
        _ = DTSetValueForKeyCatching(glass, NSNumber(value: 0), "style")
        let tint = DevTypeTheme.accent.withAlphaComponent(0.09)
        let configured =
            DTSetValueForKeyCatching(glass, tint, "tintColor")
            && DTSetValueForKeyCatching(glass, contentHost, "contentView")
        guard configured else { return false }

        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate(pin(glass, to: self))
        contentHost.translatesAutoresizingMaskIntoConstraints = true
        contentHost.frame = bounds
        contentHost.autoresizingMask = [.width, .height]
        glassSurface = glass
        return true
    }

    private func installVisualEffectFallback() {
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(contentHost)
        NSLayoutConstraint.activate(pin(effect, to: self) + pin(contentHost, to: effect))
        visualEffectView = effect
        installRim(on: self)
    }

    private func installRim(on view: NSView) {
        rimLayer.fillColor = nil
        updateRimAppearance()
        view.wantsLayer = true
        view.layer?.addSublayer(rimLayer)
    }

    private func updateRimAppearance() {
        rimLayer.lineWidth = DevTypeAccessibility.increaseContrast ? 1.2 : 0.7
        rimLayer.strokeColor = DevTypeTheme.accent.withAlphaComponent(
            DevTypeAccessibility.increaseContrast ? 0.48 : 0.30
        ).cgColor
    }

    private func updateColorsAndRim() {
        if let solid = solidBackground {
            solid.layer?.backgroundColor = DevTypeTheme.cardBackgroundSolid.cgColor
        }
        if !isUsingLiquidGlass {
            updateRimAppearance()
        }
        applyAccentState()
    }

    private func applyAccentState() {
        if isUsingLiquidGlass, let glass = glassSurface {
            let tintAlpha: CGFloat = isActive ? 0.10 : 0.04
            _ = DTSetValueForKeyCatching(
                glass,
                DevTypeTheme.accent.withAlphaComponent(tintAlpha),
                "tintColor"
            )
        } else {
            rimLayer.opacity = isActive ? 1.0 : 0.55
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
