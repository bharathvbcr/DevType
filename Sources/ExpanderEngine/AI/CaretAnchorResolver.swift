import ApplicationServices
import Cocoa
import Foundation

/// Resolves on-screen caret / selection anchor rectangles off the main thread over macOS
/// Accessibility, converts top-left Quartz/AX display coordinates into bottom-left AppKit screen
/// coordinates, and clamps floating overlays inside `NSScreen.visibleFrame`.
///
/// Runs all AX IPC on `SelectionReader.readQueue` with `AXContextChecker.messagingTimeoutSeconds`
/// (50 ms) so hung host applications never stall typing or block the main thread.
public enum CaretAnchorResolver {

    // MARK: - Attribute names

    /// Chromium / WebKit text-marker attributes matching `SelectionReader`.
    public static let selectedTextMarkerRangeAttribute = "AXSelectedTextMarkerRange"
    public static let boundsForTextMarkerRangeAttribute = "AXBoundsForTextMarkerRange"

    /// Default vertical/horizontal separation between the caret rect and an anchored overlay.
    public static let defaultGap: CGFloat = 6
    /// Minimum inset from `NSScreen.visibleFrame` edges when clamping an overlay.
    public static let defaultScreenMargin: CGFloat = 8

    // MARK: - Types

    /// Which Accessibility attribute ladder produced the caret rectangle.
    public enum Source: String, Equatable, Sendable {
        case characterRange
        case textMarkerRange
    }

    /// Typed reason why caret bounds could not be resolved (callers fall back to `positionNearTop`).
    public enum UnavailabilityReason: Equatable, Sendable {
        case axUntrusted
        case secureInputActive
        case noFocusedElement
        case axError(AXError)
        case invalidBounds
        case offScreen
    }

    /// Snapshot of an `NSScreen`'s geometry captured on the main thread so coordinate conversion
    /// and clamping remain pure and testable off-main.
    public struct ScreenDescriptor: Equatable, Sendable {
        public let frame: CGRect
        public let visibleFrame: CGRect
        public let isPrimary: Bool

        public init(frame: CGRect, visibleFrame: CGRect, isPrimary: Bool) {
            self.frame = frame
            self.visibleFrame = visibleFrame
            self.isPrimary = isPrimary
        }

        /// Captures all active screens on the main thread.
        public static func captureCurrentScreens() -> [ScreenDescriptor] {
            let screens = NSScreen.screens
            return screens.enumerated().map { index, screen in
                let isPrimary = index == 0 || screen.frame.origin == .zero
                return ScreenDescriptor(
                    frame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    isPrimary: isPrimary
                )
            }
        }
    }

    /// Resolved caret rectangle in AppKit bottom-left screen coordinates.
    public struct ResolvedAnchor: Equatable, Sendable {
        /// Caret / selection bounding box in AppKit global screen coordinates.
        public let appKitRect: CGRect
        /// Raw bounding box returned by Accessibility (Quartz top-left coordinates).
        public let axRect: CGRect
        /// Which AX attribute ladder resolved the bounds.
        public let source: Source

        public init(appKitRect: CGRect, axRect: CGRect, source: Source) {
            self.appKitRect = appKitRect
            self.axRect = axRect
            self.source = source
        }
    }

    /// Outcome of a caret anchor resolution attempt.
    public enum Outcome: Equatable, Sendable {
        case resolved(ResolvedAnchor)
        case unavailable(UnavailabilityReason)

        public var anchor: ResolvedAnchor? {
            if case .resolved(let anchor) = self { return anchor }
            return nil
        }
    }

    /// How an overlay prefers to position itself relative to the caret rectangle.
    public enum PlacementStyle: Equatable, Sendable {
        /// Prefer below the caret, flipping above when space below is insufficient.
        case belowOrAboveCaret
        /// Prefer beside (to the right of) the caret, falling back to left or below/above.
        case besideCaret
    }

    /// Which side of the caret the overlay ultimately landed on.
    public enum PlacementEdge: Equatable, Sendable {
        case below
        case above
        case trailing
        case leading
    }

    /// Final clamped AppKit origin for an overlay window.
    public struct Placement: Equatable, Sendable {
        public let origin: CGPoint
        public let edge: PlacementEdge
        public let screenVisibleFrame: CGRect

        public init(origin: CGPoint, edge: PlacementEdge, screenVisibleFrame: CGRect) {
            self.origin = origin
            self.edge = edge
            self.screenVisibleFrame = screenVisibleFrame
        }
    }

    /// Low-level result of querying bounds from a single AX element.
    public enum AXBoundsProbe: Equatable, Sendable {
        case rect(CGRect, source: Source)
        case failed(AXError)
        case invalidBounds
    }

    // MARK: - Injectable seams

    /// Main-thread facts captured once before dispatching to `SelectionReader.readQueue`.
    struct MainSnapshot: Sendable {
        let frontmostPID: pid_t?
        let screens: [ScreenDescriptor]
    }

    struct Platform {
        /// **Main queue only** (`NSWorkspace` + `NSScreen`).
        var captureMainSnapshot: () -> MainSnapshot
        var isAXTrusted: (AXContextChecker) -> Bool
        var isSecureInputActive: () -> Bool
        var probeFocusedElements: (AXContextChecker, pid_t?) -> [AXUIElement]
        var ancestors: (AXUIElement) -> [AXUIElement]
        var readBounds: (AXUIElement) -> AXBoundsProbe

        static let live = Platform(
            captureMainSnapshot: {
                let app = NSWorkspace.shared.frontmostApplication
                return MainSnapshot(
                    frontmostPID: app?.processIdentifier,
                    screens: ScreenDescriptor.captureCurrentScreens()
                )
            },
            isAXTrusted: { $0.isProcessTrusted() },
            isSecureInputActive: { AXContextChecker.isSecureEventInputEnabledLive() },
            probeFocusedElements: { checker, frontmostPID in
                let probe = checker.probeFocusedElements(
                    activateManualAccessibilityIfEmpty: false,
                    frontmostPID: frontmostPID ?? 0
                )
                return probe.candidates
            },
            ancestors: { element in
                SelectionReader.ancestors(of: element, limit: SelectionReader.maxAncestorHops)
            },
            readBounds: { element in
                CaretAnchorResolver.readAXBounds(from: element)
            }
        )
    }

    // MARK: - Public async API

    /// Resolves the active caret / selection anchor rectangle off the main thread on
    /// `SelectionReader.readQueue` using `AXContextChecker.messagingTimeoutSeconds`.
    /// `completion` is always invoked on the main queue.
    public static func resolve(
        preferredElement: AXUIElement? = nil,
        checker: AXContextChecker = .shared,
        completion: @escaping (Outcome) -> Void
    ) {
        resolve(
            preferredElement: preferredElement,
            checker: checker,
            platform: .live,
            completion: completion
        )
    }

    static func resolve(
        preferredElement: AXUIElement? = nil,
        checker: AXContextChecker = .shared,
        platform: Platform,
        completion: @escaping (Outcome) -> Void
    ) {
        let preferredHandle = preferredElement.map(AXElementHandle.init)
        let start = {
            let snapshot = platform.captureMainSnapshot()
            SelectionReader.readQueue.async {
                let outcome = resolveOnReadQueue(
                    preferredElement: preferredHandle?.element,
                    checker: checker,
                    snapshot: snapshot,
                    platform: platform
                )
                DispatchQueue.main.async {
                    completion(outcome)
                }
            }
        }
        if Thread.isMainThread {
            start()
        } else {
            DispatchQueue.main.async(execute: start)
        }
    }

    // MARK: - Pure coordinate conversion and clamping

    /// Returns `true` when `rect` is finite, non-negative, and has positive height.
    /// Collapsed carets frequently report `width == 0, height > 0` (the line height), which is
    /// valid; `CGRect.zero` (`width == 0 && height == 0`) or `height <= 0` is invalid.
    public static func isValidAXBounds(_ rect: CGRect) -> Bool {
        guard rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite else {
            return false
        }
        guard rect.size.width >= 0, rect.size.height > 0 else {
            return false
        }
        return true
    }

    /// Converts a Quartz / Accessibility top-left display rectangle into AppKit bottom-left
    /// global screen coordinates across single- and multi-monitor arrangements.
    ///
    /// In macOS global coordinates, Quartz `(0, 0)` is the top-left of the primary display while
    /// AppKit `(0, 0)` is the bottom-left of the primary display. For any display (primary or
    /// secondary positioned left, right, above, or below), `appKitY = primaryHeight - axY - height`.
    public static func convertAXRectToAppKit(
        _ axRect: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: axRect.origin.x,
            y: primaryScreenHeight - axRect.origin.y - axRect.size.height,
            width: axRect.size.width,
            height: axRect.size.height
        )
    }

    /// Resolves the primary display height used as the origin reference for AX-to-AppKit mapping.
    public static func primaryScreenHeight(in screens: [ScreenDescriptor]) -> CGFloat? {
        if let primary = screens.first(where: \.isPrimary) {
            return primary.frame.height
        }
        return screens.first?.frame.height
    }

    /// Finds the screen containing or intersecting `appKitRect`.
    public static func containingScreen(
        for appKitRect: CGRect,
        in screens: [ScreenDescriptor]
    ) -> ScreenDescriptor? {
        let probePoint = CGPoint(x: appKitRect.midX, y: appKitRect.midY)
        if let exact = screens.first(where: { $0.frame.contains(probePoint) }) {
            return exact
        }
        let expanded = appKitRect.insetBy(dx: -1, dy: -1)
        if let intersecting = screens.first(where: { $0.frame.intersects(expanded) }) {
            return intersecting
        }
        return nil
    }

    /// Computes the final screen-clamped AppKit origin for an overlay of `panelSize` anchored to
    /// `anchorRect` (in AppKit coordinates). Returns `nil` when `anchorRect` does not lie on any
    /// screen in `screens` so the caller can fall back to `FloatingPanelChrome.positionNearTop`.
    public static func resolveOverlayOrigin(
        for panelSize: CGSize,
        anchorRect: CGRect,
        screens: [ScreenDescriptor],
        style: PlacementStyle = .belowOrAboveCaret,
        gap: CGFloat = defaultGap,
        margin: CGFloat = defaultScreenMargin
    ) -> Placement? {
        guard panelSize.width > 0, panelSize.height > 0,
              isValidAXBounds(anchorRect),
              let screen = containingScreen(for: anchorRect, in: screens) else {
            return nil
        }

        let visible = screen.visibleFrame
        let minX = visible.minX + margin
        let maxX = max(minX, visible.maxX - margin - panelSize.width)
        let minY = visible.minY + margin
        let maxY = max(minY, visible.maxY - margin - panelSize.height)

        func clampX(_ rawX: CGFloat) -> CGFloat {
            min(max(rawX, minX), maxX)
        }
        func clampY(_ rawY: CGFloat) -> CGFloat {
            min(max(rawY, minY), maxY)
        }

        switch style {
        case .belowOrAboveCaret:
            let belowY = anchorRect.minY - gap - panelSize.height
            let aboveY = anchorRect.maxY + gap
            let fitsBelow = belowY >= minY
            let fitsAbove = aboveY + panelSize.height <= visible.maxY - margin
            let chosenY: CGFloat
            let edge: PlacementEdge
            if fitsBelow {
                chosenY = clampY(belowY)
                edge = .below
            } else if fitsAbove {
                chosenY = clampY(aboveY)
                edge = .above
            } else {
                let spaceBelow = anchorRect.minY - visible.minY
                let spaceAbove = visible.maxY - anchorRect.maxY
                if spaceAbove > spaceBelow {
                    chosenY = clampY(aboveY)
                    edge = .above
                } else {
                    chosenY = clampY(belowY)
                    edge = .below
                }
            }
            let chosenX = clampX(anchorRect.minX)
            return Placement(
                origin: CGPoint(x: chosenX, y: chosenY),
                edge: edge,
                screenVisibleFrame: visible
            )

        case .besideCaret:
            let trailingX = anchorRect.maxX + gap
            let leadingX = anchorRect.minX - gap - panelSize.width
            let centeredY = anchorRect.midY - panelSize.height / 2
            if trailingX + panelSize.width <= visible.maxX - margin {
                return Placement(
                    origin: CGPoint(x: clampX(trailingX), y: clampY(centeredY)),
                    edge: .trailing,
                    screenVisibleFrame: visible
                )
            }
            if leadingX >= minX {
                return Placement(
                    origin: CGPoint(x: clampX(leadingX), y: clampY(centeredY)),
                    edge: .leading,
                    screenVisibleFrame: visible
                )
            }
            return resolveOverlayOrigin(
                for: panelSize,
                anchorRect: anchorRect,
                screens: screens,
                style: .belowOrAboveCaret,
                gap: gap,
                margin: margin
            )
        }
    }

    // MARK: - Off-main AX resolution ladder

    static func resolveOnReadQueue(
        preferredElement: AXUIElement?,
        checker: AXContextChecker,
        snapshot: MainSnapshot,
        platform: Platform
    ) -> Outcome {
        guard platform.isAXTrusted(checker) else {
            return .unavailable(.axUntrusted)
        }
        guard !platform.isSecureInputActive() else {
            return .unavailable(.secureInputActive)
        }
        guard let primaryHeight = primaryScreenHeight(in: snapshot.screens) else {
            return .unavailable(.offScreen)
        }

        var candidates: [AXUIElement] = []
        if let preferredElement {
            candidates.append(preferredElement)
        }
        for element in platform.probeFocusedElements(checker, snapshot.frontmostPID) {
            if !candidates.contains(where: { CFEqual($0, element) }) {
                candidates.append(element)
            }
        }
        guard !candidates.isEmpty else {
            return .unavailable(.noFocusedElement)
        }

        var lastError: AXError?
        var sawInvalidBounds = false

        func evaluate(_ element: AXUIElement) -> Outcome? {
            switch platform.readBounds(element) {
            case .rect(let axRect, let source):
                guard isValidAXBounds(axRect) else {
                    sawInvalidBounds = true
                    return nil
                }
                let appKitRect = convertAXRectToAppKit(axRect, primaryScreenHeight: primaryHeight)
                guard containingScreen(for: appKitRect, in: snapshot.screens) != nil else {
                    return .unavailable(.offScreen)
                }
                return .resolved(ResolvedAnchor(
                    appKitRect: appKitRect,
                    axRect: axRect,
                    source: source
                ))
            case .failed(let error):
                lastError = error
                return nil
            case .invalidBounds:
                sawInvalidBounds = true
                return nil
            }
        }

        for candidate in candidates {
            if let resolved = evaluate(candidate) {
                return resolved
            }
            if lastError == .cannotComplete {
                return .unavailable(.axError(.cannotComplete))
            }
        }

        for candidate in candidates {
            for ancestor in platform.ancestors(candidate) {
                if let resolved = evaluate(ancestor) {
                    return resolved
                }
                if lastError == .cannotComplete {
                    return .unavailable(.axError(.cannotComplete))
                }
            }
        }

        if sawInvalidBounds {
            return .unavailable(.invalidBounds)
        }
        if let lastError {
            return .unavailable(.axError(lastError))
        }
        return .unavailable(.noFocusedElement)
    }

    // MARK: - Live AX IPC (character range + text marker range)

    /// Queries `kAXBoundsForRangeParameterizedAttribute` for `kAXSelectedTextRangeAttribute`,
    /// falling back to `AXBoundsForTextMarkerRange` for `AXSelectedTextMarkerRange` on Chromium
    /// and WebKit editors. Always applies `AXContextChecker.messagingTimeoutSeconds`.
    static func readAXBounds(from element: AXUIElement) -> AXBoundsProbe {
        AXContextChecker.applyMessagingTimeout(
            to: element,
            seconds: AXContextChecker.messagingTimeoutSeconds
        )
        let rangeProbe = readCharacterRangeBounds(from: element)
        switch rangeProbe {
        case .rect:
            return rangeProbe
        case .failed(.cannotComplete):
            return .failed(.cannotComplete)
        case .failed, .invalidBounds:
            let markerProbe = readTextMarkerRangeBounds(from: element)
            switch markerProbe {
            case .rect:
                return markerProbe
            case .failed(.cannotComplete):
                return .failed(.cannotComplete)
            case .invalidBounds:
                return .invalidBounds
            case .failed(let markerError):
                if case .invalidBounds = rangeProbe {
                    return .invalidBounds
                }
                if case .failed(let rangeError) = rangeProbe,
                   markerError == .attributeUnsupported || markerError == .noValue {
                    return .failed(rangeError)
                }
                return .failed(markerError)
            }
        }
    }

    private static func readCharacterRangeBounds(from element: AXUIElement) -> AXBoundsProbe {
        var rangeRef: CFTypeRef?
        let rangeStatus = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        )
        guard rangeStatus == .success else {
            return .failed(rangeStatus)
        }
        guard let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return .invalidBounds
        }
        return copyRectParameterizedAttribute(
            element: element,
            attribute: kAXBoundsForRangeParameterizedAttribute as CFString,
            parameter: rangeRef,
            source: .characterRange
        )
    }

    private static func readTextMarkerRangeBounds(from element: AXUIElement) -> AXBoundsProbe {
        var markerRangeRef: CFTypeRef?
        let markerStatus = AXUIElementCopyAttributeValue(
            element,
            selectedTextMarkerRangeAttribute as CFString,
            &markerRangeRef
        )
        guard markerStatus == .success else {
            return .failed(markerStatus)
        }
        guard let markerRangeRef else {
            return .invalidBounds
        }
        return copyRectParameterizedAttribute(
            element: element,
            attribute: boundsForTextMarkerRangeAttribute as CFString,
            parameter: markerRangeRef,
            source: .textMarkerRange
        )
    }

    private static func copyRectParameterizedAttribute(
        element: AXUIElement,
        attribute: CFString,
        parameter: CFTypeRef,
        source: Source
    ) -> AXBoundsProbe {
        var boundsRef: CFTypeRef?
        let boundsStatus = AXUIElementCopyParameterizedAttributeValue(
            element,
            attribute,
            parameter,
            &boundsRef
        )
        guard boundsStatus == .success else {
            return .failed(boundsStatus)
        }
        guard let boundsRef, CFGetTypeID(boundsRef) == AXValueGetTypeID() else {
            return .invalidBounds
        }
        let axValue = unsafeBitCast(boundsRef, to: AXValue.self)
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect) else {
            return .invalidBounds
        }
        guard isValidAXBounds(rect) else {
            return .invalidBounds
        }
        return .rect(rect, source: source)
    }
}
