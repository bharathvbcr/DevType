import AppKit
import Carbon.HIToolbox
import DevTypeSafety
import ExpanderEngine

/// Compact, non-activating floating progress pill shown while a direct-mode AI
/// transform is running. Never steals keyboard focus from the source app, and
/// lets the user abort inference via the Cancel button or Escape key.
enum AITransformHUDPanel {
    static let panelSize = NSSize(width: 300, height: 40)

    private final class NonActivatingHUDPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class CancelTarget: NSObject {
        let onCancel: () -> Void
        init(onCancel: @escaping () -> Void) {
            self.onCancel = onCancel
        }
        @objc func cancelTapped() {
            onCancel()
        }
    }

    private static var panel: NSPanel?
    private static var spinner: NSProgressIndicator?
    private static var cancelTarget: CancelTarget?
    private static var monitors: [Any] = []
    private static var currentTitle: String?

    static var isVisible: Bool { panel != nil }
    static var panelForTesting: NSPanel? { panel }
    static var currentTitleForTesting: String? { currentTitle }

    /// Shows the floating progress pill near the top center of the active screen.
    static func show(
        actionName: String,
        loc: LocalizationManager = .shared,
        onCancel: @escaping () -> Void
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                show(actionName: actionName, loc: loc, onCancel: onCancel)
            }
            return
        }

        dismiss(immediate: true)

        let runningTitle = loc.s("ai.hud.running", actionName)
        currentTitle = runningTitle

        let hudPanel = NonActivatingHUDPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(hudPanel)
        hudPanel.level = .statusBar
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hudPanel.setAccessibilityTitle(loc.s("ai.hud.ax.title"))
        hudPanel.setAccessibilityLabel(runningTitle)

        let target = CancelTarget {
            triggerCancel()
        }
        cancelTarget = target

        let (content, indicator) = makeContent(
            runningTitle: runningTitle,
            loc: loc,
            target: target
        )
        hudPanel.contentView = content
        spinner = indicator
        positionTopCenter(hudPanel)

        panel = hudPanel
        installEscapeMonitors()

        WindowOrdering.logCaught(
            DTOrderFrontRegardlessCatchingException(hudPanel),
            context: "AITransformHUD"
        )
        if DevTypeAccessibility.reduceMotion {
            hudPanel.alphaValue = 1
        } else {
            hudPanel.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                hudPanel.animator().alphaValue = 1
            }
        }

        DevTypeAccessibility.announce(runningTitle)
    }

    static func dismiss(immediate: Bool = false) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { dismiss(immediate: immediate) }
            return
        }
        removeEscapeMonitors()
        spinner?.stopAnimation(nil)
        spinner = nil
        cancelTarget = nil
        currentTitle = nil

        guard let existing = panel else { return }
        panel = nil

        if immediate || DevTypeAccessibility.reduceMotion {
            existing.close()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            existing.animator().alphaValue = 0
        } completionHandler: {
            existing.close()
        }
    }

    static func triggerCancelForTesting() {
        triggerCancel()
    }

    private static func triggerCancel() {
        let handler = cancelTarget?.onCancel
        dismiss(immediate: true)
        handler?()
    }

    // MARK: - Content & Layout

    private static func makeContent(
        runningTitle: String,
        loc: LocalizationManager,
        target: CancelTarget
    ) -> (NSView, NSProgressIndicator?) {
        let glass = GlassContainerView(
            cornerRadius: panelSize.height / 2,
            tint: DevTypeTheme.accent.withAlphaComponent(0.10),
            material: .hudWindow
        )
        glass.frame = NSRect(origin: .zero, size: panelSize)
        let root = glass.contentView

        let leadingIndicator: NSView
        let progressIndicator: NSProgressIndicator?
        if DevTypeAccessibility.reduceMotion {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.image = DevTypeTheme.tintedSymbol(
                "sparkles",
                size: 13,
                weight: .semibold,
                color: DevTypeTheme.accent
            )
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.setAccessibilityElement(false)
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16)
            ])
            leadingIndicator = icon
            progressIndicator = nil
        } else {
            let indicator = NSProgressIndicator()
            indicator.style = .spinning
            indicator.controlSize = .small
            indicator.isDisplayedWhenStopped = false
            indicator.translatesAutoresizingMaskIntoConstraints = false
            indicator.setAccessibilityElement(false)
            indicator.startAnimation(nil)
            NSLayoutConstraint.activate([
                indicator.widthAnchor.constraint(equalToConstant: 16),
                indicator.heightAnchor.constraint(equalToConstant: 16)
            ])
            leadingIndicator = indicator
            progressIndicator = indicator
        }

        let label = DevTypeTheme.makeLabel(
            runningTitle,
            font: DevTypeTheme.font(13, .medium),
            color: DevTypeTheme.textPrimary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let cancelButton = CapsuleButton(
            title: loc.s("common.cancel") + "  ⎋",
            style: .secondary,
            target: target,
            action: #selector(CancelTarget.cancelTapped)
        )
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.font = DevTypeTheme.font(11.5, .medium)
        cancelButton.setAccessibilityLabel(loc.s("common.cancel"))

        root.addSubview(leadingIndicator)
        root.addSubview(label)
        root.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            leadingIndicator.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            leadingIndicator.centerYAnchor.constraint(equalTo: root.centerYAnchor),

            label.leadingAnchor.constraint(equalTo: leadingIndicator.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -10),

            cancelButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            cancelButton.centerYAnchor.constraint(equalTo: root.centerYAnchor)
        ])

        return (glass, progressIndicator)
    }

    private static func positionTopCenter(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let frame = screen?.visibleFrame else { panel.center(); return }
        let size = panel.frame.size
        panel.setFrameOrigin(
            NSPoint(
                x: frame.midX - size.width / 2,
                y: frame.maxY - size.height - 16
            )
        )
    }

    // MARK: - Escape Key Monitoring

    private static func isPlainEscape(_ event: NSEvent) -> Bool {
        event.keyCode == UInt16(kVK_Escape)
            && event.modifierFlags.intersection([.command, .option, .control]).isEmpty
    }

    private static func installEscapeMonitors() {
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            guard isPlainEscape(event) else { return event }
            DispatchQueue.main.async { triggerCancel() }
            return nil
        }) {
            monitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { event in
            guard isPlainEscape(event) else { return }
            DispatchQueue.main.async { triggerCancel() }
        }) {
            monitors.append(global)
        }
    }

    private static func removeEscapeMonitors() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
    }
}
