import AppKit
import ApplicationServices
import DevTypeSafety
import ExpanderEngine

/// Lightweight, non-activating floating completion chip modeled on `ActivityStatusHUDPanel`
/// and `ToastPanel`. Never steals focus (`canBecomeKey == false`, `canBecomeMain == false`,
/// `ignoresMouseEvents == true`), anchors near AX caret bounds when available, and falls back
/// to a non-overlapping active-window / screen-edge HUD position for AX-opaque apps.
@MainActor
final class ProactiveCompletionChipPanel: NSPanel, ThemeReactive {
    static let shared = ProactiveCompletionChipPanel()

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static let minimumWidth: CGFloat = 220
    static let maximumWidth: CGFloat = 420
    static let caretVerticalOffset: CGFloat = 6
    static let edgeMargin: CGFloat = 12
    static let hudClearanceSpacing: CGFloat = 8

    private let surfaceContainer: AdaptivePanelContainer
    private let suggestionLabel: NSTextField
    private let hintLabel: NSTextField
    private(set) var currentSuggestion: String = ""

    init() {
        self.surfaceContainer = AdaptivePanelContainer(
            cornerRadius: DevTypeTheme.Radius.card,
            material: .hudWindow,
            blendingMode: .behindWindow
        )
        self.suggestionLabel = DevTypeTheme.makeLabel(
            "",
            style: .callout,
            weight: .regular,
            color: DevTypeTheme.textPrimary
        )
        self.hintLabel = DevTypeTheme.makeLabel(
            "Tab ↵  ·  ⌥→ word  ·  Esc",
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 54),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        DevTypeTheme.styleFloatingPanel(self)
        level = .floating
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = false

        setAccessibilityTitle("Inline Completion Suggestion")
        setAccessibilityLabel("Inline Completion Suggestion")

        setupLayout()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    private func setupLayout() {
        suggestionLabel.maximumNumberOfLines = 2
        suggestionLabel.lineBreakMode = .byTruncatingTail
        suggestionLabel.preferredMaxLayoutWidth = Self.maximumWidth - 28

        hintLabel.maximumNumberOfLines = 1
        hintLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [suggestionLabel, hintLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        let host = surfaceContainer.contentView
        host.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: host.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -8)
        ])

        contentView = surfaceContainer
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        suggestionLabel.textColor = DevTypeTheme.textPrimary
        hintLabel.textColor = DevTypeTheme.textSecondary
    }

    /// Presents or updates the non-activating completion chip with `suggestion`.
    func show(
        suggestion: String,
        caretBounds: CGRect? = nil,
        activeWindowFrame: CGRect? = nil
    ) {
        let trimmed = suggestion.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else {
            dismiss()
            return
        }

        currentSuggestion = suggestion
        suggestionLabel.stringValue = trimmed
        let maximumWidth = ThemeEngine.shared.snapshot.scaled(Self.maximumWidth)
        suggestionLabel.preferredMaxLayoutWidth = maximumWidth - 28
        surfaceContainer.layoutSubtreeIfNeeded()

        let fitting = surfaceContainer.fittingSize
        let panelWidth = min(maximumWidth, max(Self.minimumWidth, ceil(fitting.width)))
        let panelHeight = max(44, ceil(fitting.height))
        let panelSize = CGSize(width: panelWidth, height: panelHeight)

        let screen = Self.resolveTargetScreen(
            caretBounds: caretBounds,
            activeWindowFrame: activeWindowFrame
        )
        let occupiedFrames = screen.flatMap { ActivityStatusHUDPanel.visibleFrame(on: $0) }.map { [$0] } ?? []
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_440, height: 900)

        let targetFrame = Self.computeFrame(
            panelSize: panelSize,
            caretBounds: caretBounds,
            activeWindowFrame: activeWindowFrame,
            screenVisibleFrame: visibleFrame,
            occupiedHUDFrames: occupiedFrames
        )

        setFrame(targetFrame, display: true)
        WindowOrdering.logCaught(
            DTOrderFrontRegardlessCatchingException(self),
            context: "ProactiveCompletionChip"
        )
    }

    /// Hides the completion chip without affecting focus.
    func dismiss() {
        currentSuggestion = ""
        suggestionLabel.stringValue = ""
        if isVisible {
            orderOut(nil)
        }
    }

    // MARK: - Pure frame anchoring (unit-tested)

    /// Computes the chip frame in AppKit screen coordinates (origin bottom-left).
    /// - When `caretBounds` is available, anchors directly below the caret (flipping above if
    ///   clipped by the bottom of `screenVisibleFrame`).
    /// - When `caretBounds` is `nil` (AX-opaque apps), falls back to a top-right edge anchor
    ///   within `activeWindowFrame` (or `screenVisibleFrame`), nudged clear of `occupiedHUDFrames`.
    static func computeFrame(
        panelSize: CGSize,
        caretBounds: CGRect?,
        activeWindowFrame: CGRect?,
        screenVisibleFrame: CGRect,
        occupiedHUDFrames: [CGRect] = []
    ) -> CGRect {
        let minX = screenVisibleFrame.minX + edgeMargin
        let maxX = max(minX, screenVisibleFrame.maxX - panelSize.width - edgeMargin)
        let minY = screenVisibleFrame.minY + edgeMargin
        let maxY = max(minY, screenVisibleFrame.maxY - panelSize.height - edgeMargin)

        if let caretBounds, caretBounds.width >= 0, caretBounds.height >= 0 {
            let clampedX = min(maxX, max(minX, caretBounds.minX))
            let belowY = caretBounds.minY - panelSize.height - caretVerticalOffset
            let aboveY = caretBounds.maxY + caretVerticalOffset
            let resolvedY: CGFloat
            if belowY >= minY {
                resolvedY = min(maxY, belowY)
            } else if aboveY <= maxY {
                resolvedY = max(minY, aboveY)
            } else {
                resolvedY = min(maxY, max(minY, belowY))
            }
            return CGRect(
                x: clampedX,
                y: resolvedY,
                width: panelSize.width,
                height: panelSize.height
            )
        }

        // AX-opaque fallback: anchor near the top-right edge of the active window (or screen),
        // nudging downward below any occupied HUD frames so overlays never collide.
        let anchorBounds = activeWindowFrame ?? screenVisibleFrame
        let preferredX = anchorBounds.maxX - panelSize.width - edgeMargin
        let clampedX = min(maxX, max(minX, preferredX))
        var candidateY = min(maxY, max(minY, anchorBounds.maxY - panelSize.height - edgeMargin))

        var candidate = CGRect(
            x: clampedX,
            y: candidateY,
            width: panelSize.width,
            height: panelSize.height
        )
        for occupied in occupiedHUDFrames.sorted(by: { $0.maxY > $1.maxY })
            where candidate.intersects(occupied) {
            candidateY = max(minY, occupied.minY - panelSize.height - hudClearanceSpacing)
            candidate.origin.y = candidateY
        }
        return candidate
    }

    private static func resolveTargetScreen(
        caretBounds: CGRect?,
        activeWindowFrame: CGRect?
    ) -> NSScreen? {
        if let caretBounds {
            let center = CGPoint(x: caretBounds.midX, y: caretBounds.midY)
            if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return match
            }
        }
        if let activeWindowFrame {
            let center = CGPoint(x: activeWindowFrame.midX, y: activeWindowFrame.midY)
            if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return match
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    // MARK: - Bounded AX caret & active-window geometry queries (off tap thread)

    /// Queries the focused AX element's caret bounds in AppKit screen coordinates using
    /// `AXContextChecker.messagingTimeoutSeconds` (50 ms). Returns `nil` in AX-opaque apps.
    nonisolated static func queryAXCaretBounds(
        expectedPID: pid_t?,
        primaryScreenHeight: CGFloat
    ) -> CGRect? {
        guard !AXContextChecker.isSecureEventInputEnabledLive(),
              AXContextChecker.shared.isProcessTrusted() else {
            return nil
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXContextChecker.applyMessagingTimeout(to: systemWide)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        ) == .success, let focusedRef else {
            return nil
        }
        // swiftlint:disable:next force_cast
        let element = focusedRef as! AXUIElement
        AXContextChecker.applyMessagingTimeout(to: element)

        if let expectedPID, expectedPID > 0 {
            var elementPID: pid_t = 0
            if AXUIElementGetPid(element, &elementPID) == .success, elementPID != expectedPID {
                return nil
            }
        }

        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        ) == .success, let rangeRef else {
            return nil
        }
        // swiftlint:disable:next force_cast
        let rangeValue = rangeRef as! AXValue
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeValue,
            &boundsRef
        ) == .success, let boundsRef else {
            return nil
        }
        // swiftlint:disable:next force_cast
        let boundsValue = boundsRef as! AXValue
        var quartzRect = CGRect.zero
        guard AXValueGetValue(boundsValue, .cgRect, &quartzRect),
              quartzRect.origin.x.isFinite,
              quartzRect.origin.y.isFinite else {
            return nil
        }

        // Convert Quartz top-left coordinates to AppKit bottom-left coordinates.
        let appKitY = primaryScreenHeight - quartzRect.origin.y - quartzRect.size.height
        return CGRect(
            x: quartzRect.origin.x,
            y: appKitY,
            width: quartzRect.size.width,
            height: quartzRect.size.height
        )
    }
}
