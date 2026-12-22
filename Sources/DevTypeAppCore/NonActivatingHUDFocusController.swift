import AppKit
import DevTypeSafety

/// Shared `@MainActor` coordinator for non-activating floating HUD panels (`VoiceHUDPanel`,
/// `ActivityStatusHUDPanel`) that support opt-in keyboard focus.
///
/// Encapsulates:
/// - Capturing the prior frontmost application before taking opt-in key focus.
/// - Taking key focus without activating DevType via `DTOrderFrontRegardlessCatchingException`
///   and `DTMakeKeyCatchingException`.
/// - Releasing key focus via `orderOut(nil)` followed by `DTOrderFrontRegardlessCatchingException`
///   (never calling `resignKey()` directly, which only runs the notification override and leaves
///   a non-activating panel key).
/// - Restoring the prior frontmost application safely in both activating and non-activating modes
///   without stealing focus if the user has switched to another application.
@MainActor
final class NonActivatingHUDFocusController {
    private let logContext: String
    private let frontmostApplicationProvider: () -> NSRunningApplication?
    private let appActivator: (NSRunningApplication) -> Void
    private let ownProcessIdentifierProvider: () -> pid_t
    private let orderFrontCaught: (NSWindow, String) -> Void
    private let takeKeyCaught: (NSWindow, String) -> Void
    private let orderOut: (NSWindow) -> Void
    private let isKeyWindowProvider: (NSWindow) -> Bool
    private let isVisibleProvider: (NSWindow) -> Bool

    private(set) var priorFrontmostApplication: NSRunningApplication?
    private var isReleasingFocus = false

    init(
        logContext: String,
        frontmostApplicationProvider: @escaping () -> NSRunningApplication? = {
            NSWorkspace.shared.frontmostApplication
        },
        appActivator: @escaping (NSRunningApplication) -> Void = { app in
            _ = app.activate(options: [])
        },
        ownProcessIdentifierProvider: @escaping () -> pid_t = {
            ProcessInfo.processInfo.processIdentifier
        },
        orderFrontCaught: @escaping (NSWindow, String) -> Void = { window, context in
            WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(window), context: context)
        },
        takeKeyCaught: @escaping (NSWindow, String) -> Void = { window, context in
            WindowOrdering.logCaught(DTMakeKeyCatchingException(window), context: context)
        },
        orderOut: @escaping (NSWindow) -> Void = { window in
            window.orderOut(nil)
        },
        isKeyWindowProvider: @escaping (NSWindow) -> Bool = { $0.isKeyWindow },
        isVisibleProvider: @escaping (NSWindow) -> Bool = { $0.isVisible }
    ) {
        self.logContext = logContext
        self.frontmostApplicationProvider = frontmostApplicationProvider
        self.appActivator = appActivator
        self.ownProcessIdentifierProvider = ownProcessIdentifierProvider
        self.orderFrontCaught = orderFrontCaught
        self.takeKeyCaught = takeKeyCaught
        self.orderOut = orderOut
        self.isKeyWindowProvider = isKeyWindowProvider
        self.isVisibleProvider = isVisibleProvider
    }

    /// Captures the current frontmost application if one has not already been recorded and it is
    /// not DevType itself.
    func capturePriorFrontmostApplicationIfNeeded() {
        guard priorFrontmostApplication == nil else { return }
        let ownPID = ownProcessIdentifierProvider()
        if let frontmost = frontmostApplicationProvider(),
           frontmost.processIdentifier != ownPID {
            priorFrontmostApplication = frontmost
        }
    }

    /// Explicitly focuses a visible non-activating HUD panel for keyboard navigation without
    /// activating DevType.
    ///
    /// `takeKey` replaces the default key-taking step for a HUD that must keep that call at its
    /// own site (`VoiceHUDPanel`).
    @discardableResult
    func focusPanel(
        _ panel: NSWindow,
        initialFirstResponder: NSView? = nil,
        takeKey: (() -> Void)? = nil
    ) -> Bool {
        guard isVisibleProvider(panel) else { return false }
        capturePriorFrontmostApplicationIfNeeded()
        orderFrontCaught(panel, "\(logContext).focus")
        if let takeKey {
            takeKey()
        } else {
            takeKeyCaught(panel, "\(logContext).focus")
        }
        if let target = initialFirstResponder ?? panel.initialFirstResponder {
            panel.makeFirstResponder(target)
        }
        return true
    }

    /// Handles a system `resignKey()` notification on the HUD panel.
    ///
    /// When the user switches to another application outside an explicit focus-release or
    /// dismissal flow, clears the captured prior app so a later `hide()` or `close()` cannot
    /// pull focus back to a stale app.
    func handleResignKey(shouldClearPriorIfSwitched: Bool = true) {
        guard shouldClearPriorIfSwitched, !isReleasingFocus else { return }
        let ownPID = ownProcessIdentifierProvider()
        if let frontmost = frontmostApplicationProvider(),
           frontmost.processIdentifier != ownPID {
            priorFrontmostApplication = nil
        }
    }

    /// Releases opt-in key focus by ordering the panel out and, if it was visible and
    /// `keepVisibleIfShowing` is true, immediately ordering it back in front without becoming key,
    /// then restores the prior frontmost application when safe.
    func releaseKeyFocusAndRestorePriorApp(
        from panel: NSWindow,
        keepVisibleIfShowing: Bool = true
    ) {
        isReleasingFocus = true
        defer { isReleasingFocus = false }
        if isKeyWindowProvider(panel) {
            let wasVisible = isVisibleProvider(panel)
            orderOut(panel)
            if keepVisibleIfShowing, wasVisible {
                orderFrontCaught(panel, "\(logContext).releaseFocus")
            }
        }
        restorePriorFrontmostApplication()
    }

    /// Executes a panel dismissal action (`orderOut(nil)` or `super.close()`) while preserving the
    /// captured prior app across any synchronous `resignKey()` notification, then restores the
    /// prior frontmost application when safe.
    func performDismissal(_ dismissAction: () -> Void) {
        isReleasingFocus = true
        defer { isReleasingFocus = false }
        dismissAction()
        restorePriorFrontmostApplication()
    }

    /// Restores the captured prior frontmost application if it is safe to do so.
    ///
    /// Restores focus both when DevType itself became frontmost and when the captured prior app
    /// remained frontmost (non-activating panel mode). If the user switched to a third app, the
    /// capture is discarded without stealing focus.
    func restorePriorFrontmostApplication() {
        guard let prior = priorFrontmostApplication else { return }
        priorFrontmostApplication = nil
        let ownPID = ownProcessIdentifierProvider()
        guard prior.processIdentifier != ownPID,
              let frontmost = frontmostApplicationProvider() else {
            return
        }
        let isDevTypeFrontmost = frontmost.processIdentifier == ownPID
        let isPriorStillFrontmost = frontmost.processIdentifier == prior.processIdentifier
        guard isDevTypeFrontmost || isPriorStillFrontmost else { return }
        appActivator(prior)
    }
}
