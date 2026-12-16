import AppKit
import ExpanderEngine

/// Shared accessibility, focus-handoff, and speech-highlight coordinator for floating voice
/// overlays (`VoiceHUDPanel` and `VoiceRecoveryPopoverController`).
///
/// Strictly `@MainActor`-isolated so focus state transitions, auto-dismiss gating, transcript
/// cell synchronization, header toggle semantics, and `differentiateWithoutColor` highlight
/// attributes can be verified deterministically in unit tests.
@MainActor
final class VoiceOverlayAccessibilityCoordinator {
    /// Explicit keyboard focus ownership across the Voice HUD and its anchored recovery popover.
    enum FocusState: Equatable {
        case inactive
        case hudFocused
        case popoverPresented(returnFocusToHUD: Bool)
    }

    /// Why the recovery popover closed, used to decide whether keyboard focus returns to the HUD.
    enum PopoverCloseReason: Equatable {
        case dismissed
        case inserted
        case discarded
        case retried
        case programmatic
    }

    /// Side effects to apply after `VoiceHUDPanel.resignKey()`.
    struct ResignKeyDecision: Equatable {
        let shouldClearPriorFrontmostAppIfSwitched: Bool
        let autoDismissDelay: TimeInterval?
    }

    /// Side effects to apply after the anchored recovery popover closes.
    enum PopoverCloseDecision: Equatable {
        case none
        case returnFocusToHUD
        case scheduleAutoDismiss(TimeInterval)
    }

    private let localization: LocalizationManager
    private(set) var focusState: FocusState = .inactive

    init(localization: LocalizationManager = .shared) {
        self.localization = localization
    }

    /// True while the user explicitly focused the HUD for keyboard interaction.
    var isExplicitFocusActive: Bool {
        focusState == .hudFocused
    }

    /// True while the anchored recovery popover is actively presented.
    var isPopoverPresented: Bool {
        if case .popoverPresented = focusState {
            return true
        }
        return false
    }

    // MARK: - Focus & Auto-Dismiss State Machine

    /// Records explicit keyboard focus on the HUD.
    @discardableResult
    func hudDidFocusForKeyboardInteraction() -> FocusState {
        focusState = .hudFocused
        return focusState
    }

    /// Records that the anchored recovery popover is about to present, capturing whether
    /// keyboard focus should return to the HUD when the popover is dismissed.
    @discardableResult
    func popoverWillPresent(isHUDKeyWindow: Bool) -> FocusState {
        let shouldReturnFocus = (focusState == .hudFocused) || isHUDKeyWindow
        focusState = .popoverPresented(returnFocusToHUD: shouldReturnFocus)
        return focusState
    }

    /// Evaluates a `VoiceHUDPanel.resignKey()` transition.
    ///
    /// While the recovery popover is presented, resigning key on the HUD is expected and must
    /// preserve `popoverPresented(returnFocusToHUD:)`, keep the captured prior app intact, and
    /// leave auto-dismiss paused.
    func hudDidResignKey(
        isPopoverShown: Bool,
        isPinned: Bool,
        isVisible: Bool,
        terminalDismissDelay: TimeInterval?
    ) -> ResignKeyDecision {
        if isPopoverPresented || isPopoverShown {
            return ResignKeyDecision(
                shouldClearPriorFrontmostAppIfSwitched: false,
                autoDismissDelay: nil
            )
        }
        focusState = .inactive
        let delay: TimeInterval? = (!isPinned && isVisible) ? terminalDismissDelay : nil
        return ResignKeyDecision(
            shouldClearPriorFrontmostAppIfSwitched: true,
            autoDismissDelay: delay
        )
    }

    /// Evaluates closing of the anchored recovery popover and returns whether focus should
    /// return to the HUD or terminal auto-dismiss should be scheduled.
    func popoverDidClose(
        reason: PopoverCloseReason,
        isHUDVisible: Bool,
        isPinned: Bool,
        isHUDKeyWindow: Bool,
        terminalDismissDelay: TimeInterval?
    ) -> PopoverCloseDecision {
        let previousState = focusState
        switch previousState {
        case .popoverPresented(let returnFocusToHUD):
            if reason == .dismissed, returnFocusToHUD, isHUDVisible {
                focusState = .hudFocused
                return .returnFocusToHUD
            }
            focusState = .inactive
            if reason == .dismissed,
               shouldScheduleAutoDismiss(
                   isPinned: isPinned,
                   isVisible: isHUDVisible,
                   isHUDKeyWindow: isHUDKeyWindow,
                   isPopoverShown: false
               ),
               let delay = terminalDismissDelay {
                return .scheduleAutoDismiss(delay)
            }
            return .none

        case .hudFocused, .inactive:
            if reason == .dismissed,
               shouldScheduleAutoDismiss(
                   isPinned: isPinned,
                   isVisible: isHUDVisible,
                   isHUDKeyWindow: isHUDKeyWindow,
                   isPopoverShown: false
               ),
               let delay = terminalDismissDelay {
                return .scheduleAutoDismiss(delay)
            }
            return .none
        }
    }

    /// Releases explicit keyboard focus (e.g. Escape on a non-speaking HUD) and returns the
    /// terminal auto-dismiss delay if auto-dismiss should resume.
    func hudDidReleaseFocus(
        isPinned: Bool,
        isVisible: Bool,
        isPopoverShown: Bool,
        terminalDismissDelay: TimeInterval?
    ) -> TimeInterval? {
        focusState = .inactive
        guard shouldScheduleAutoDismiss(
            isPinned: isPinned,
            isVisible: isVisible,
            isHUDKeyWindow: false,
            isPopoverShown: isPopoverShown
        ) else {
            return nil
        }
        return terminalDismissDelay
    }

    /// Clears focus state when the HUD closes or hides.
    func hudDidDismiss() {
        focusState = .inactive
    }

    /// Single gate deciding whether terminal auto-dismiss may be scheduled or fire.
    func shouldScheduleAutoDismiss(
        isPinned: Bool,
        isVisible: Bool,
        isHUDKeyWindow: Bool,
        isPopoverShown: Bool
    ) -> Bool {
        !isPinned
            && isVisible
            && !isHUDKeyWindow
            && !isExplicitFocusActive
            && !isPopoverPresented
            && !isPopoverShown
    }

    // MARK: - Transcript & Speaking View Accessibility

    /// Keeps `NSTextField` and its underlying `NSCell` accessibility value overrides synchronized
    /// so VoiceOver never reads stale canonical transcript values across state changes or hides.
    func setTranscriptAccessibilityOverride(_ value: String?, on label: NSTextField) {
        label.setAccessibilityValue(value)
        label.cell?.setAccessibilityValue(value)
    }

    /// Clears any explicit accessibility value override on both the label and its cell.
    func clearTranscriptAccessibilityOverride(on label: NSTextField) {
        setTranscriptAccessibilityOverride(nil, on: label)
    }

    /// Applies the localized VoiceOver label to the speaking playback text view.
    func configureSpeakingTextViewAccessibility(_ textView: NSTextView) {
        textView.setAccessibilityLabel(localization.s("voice.hud.ax.speakingText"))
    }

    // MARK: - Header Toggle Semantics

    /// Standardizes a binary HUD header toggle (`pinBtn`, `compactBtn`) with `.checkBox` role,
    /// a stable localized label, and numeric `0`/`1` accessibility value.
    func configureHeaderToggle(
        _ button: NSButton,
        labelKey: String,
        isOn: Bool
    ) {
        let label = localization.s(labelKey)
        let value = isOn ? 1 : 0
        button.setAccessibilityRole(.checkBox)
        button.cell?.setAccessibilityRole(.checkBox)
        button.setAccessibilityLabel(label)
        button.setAccessibilityValue(value)
        button.cell?.setAccessibilityValue(value)
    }

    // MARK: - Spoken Highlight Attributes

    /// Base text attributes for the speaking passage inside `VoiceHUDPanel`.
    static func speakingBaseAttributes(
        snapshot: ThemeSnapshot = ThemeEngine.currentSnapshot
    ) -> [NSAttributedString.Key: Any] {
        [
            .font: snapshot.font(for: .subheadline, weight: .regular),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
    }

    /// Highlight attributes for the currently spoken word. Adds a single underline alongside color
    /// and font weight whenever Differentiate Without Color is enabled.
    static func speakingHighlightAttributes(
        snapshot: ThemeSnapshot = ThemeEngine.currentSnapshot
    ) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: snapshot.font(for: .subheadline, weight: .semibold),
            .foregroundColor: DevTypeTheme.accent
        ]
        let differentiateWithoutColor = DevTypeAccessibility.differentiateWithoutColorOverride
            ?? snapshot.differentiateWithoutColor
        if differentiateWithoutColor {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            attributes[.underlineColor] = DevTypeTheme.accent
        }
        return attributes
    }
}
