import AppKit

extension DevTypeAccessibility {
    /// Internal test override; `nil` in production so live system state governs.
    static var prefersKeyboardOperablePanelsOverride: Bool?

    /// The user works through VoiceOver, Switch Control or Full Keyboard Access, so a panel that
    /// refuses keyboard focus would leave its buttons out of reach.
    static var prefersKeyboardOperablePanels: Bool {
        prefersKeyboardOperablePanelsOverride
            ?? (NSWorkspace.shared.isVoiceOverEnabled
                || NSWorkspace.shared.isSwitchControlEnabled
                || DevTypeFocusRing.isFullKeyboardAccessEnabled)
    }
}
