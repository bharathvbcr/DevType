import AppKit
import DevTypeSafety
import ExpanderEngine

/// Logs an `NSException` already caught below a pure ObjC frame.
///
/// The `@catch` lives in `DevTypeSafety.m`. This helper must not pass a Swift
/// closure into ObjC: the exception would unwind through a Swift frame and abort.
enum WindowOrdering {
    /// `nil` windows are a no-op, matching the previous `window?.` call sites.
    /// The ObjC trampoline takes a non-null `NSWindow`.
    static func makeKeyAndOrderFront(_ window: NSWindow?, context: String) {
        guard let window else { return }
        logCaught(DTMakeKeyAndOrderFrontCatchingException(window), context: context)
    }

    static func logCaught(_ raised: NSException?, context: String) {
        guard let raised else { return }
        DevTypeLog.app.error(
            """
            [\(context, privacy: .public)] window ordering raised \(DevTypeLog.boundedPublicIdentifier(raised.name.rawValue, label: "exceptionName"), privacy: .public): \
            \(DevTypeLog.publicTextMetadata(raised.reason), privacy: .public)
            stackFrames=\(raised.callStackReturnAddresses.count, privacy: .public)
            """
        )
    }

    /// Returns `true` when an interactive floating panel should be ordered front and made key
    /// without calling `NSApp.activate(ignoringOtherApps:)` so full-screen Spaces stay active.
    static func shouldPresentWithoutAppActivation(
        panel: NSPanel,
        aboveWindow: NSWindow?,
        activationPolicy: NSApplication.ActivationPolicy
    ) -> Bool {
        aboveWindow == nil
            && activationPolicy == .accessory
            && panel.styleMask.contains(.nonactivatingPanel)
    }

    /// Orders an interactive floating panel front and gives it key focus through the ObjC
    /// exception catches.
    ///
    /// Free-floating `.nonactivatingPanel` overlays in `.accessory` mode avoid
    /// `NSApp.activate(ignoringOtherApps: true)` so macOS does not switch away from a
    /// full-screen app Space. In-app sheets (`aboveWindow != nil`) and `.regular` mode keep
    /// standard app activation and `makeKeyAndOrderFront`.
    static func presentInteractivePanel(
        _ panel: NSPanel?,
        aboveWindow: NSWindow? = nil,
        context: String,
        activationPolicy: NSApplication.ActivationPolicy? = nil
    ) {
        guard let panel else { return }
        let policy = activationPolicy ?? NSApplication.shared.activationPolicy()
        if shouldPresentWithoutAppActivation(
            panel: panel,
            aboveWindow: aboveWindow,
            activationPolicy: policy
        ) {
            logCaught(DTOrderFrontRegardlessCatchingException(panel), context: context)
            logCaught(DTMakeKeyCatchingException(panel), context: context)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            WindowOrdering.makeKeyAndOrderFront(panel, context: context)
        }
    }
}
