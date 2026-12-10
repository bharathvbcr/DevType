import Carbon.HIToolbox
import Foundation

/// Pure decision for how a swallowed terminator is handled after a matched snippet expands.
///
/// - `.none`: The snippet is in `.immediate` or `.abandonDelimiter` mode (or no terminator was
///   swallowed), so nothing is re-inserted.
/// - `.appendToText(String)`: Printable delimiter with no active `{{cursor}}` offset and no
///   `%key:` trailing keys. Appended directly to the injected payload so the expansion and
///   delimiter land atomically and `ExpansionUndoPolicy.undoPointAllowed` remains valid.
/// - `.replaySwallowedKey`: Control delimiter (Return, Tab) or an expansion with an active
///   `{{cursor}}` offset, `%key:` trailing keys, or image payload. Replayed after delivery through
///   the swallowed `SwallowedKey` HID path so app-specific key handling and caret placement stay
///   accurate.
public enum DelimiterReplayPlan: Equatable, Sendable {
    case none
    case appendToText(String)
    case replaySwallowedKey

    /// True when the swallowed terminator key is a control key (Return, Keypad Enter, Tab, or any
    /// control/newline scalar) whose app-specific behavior requires HID key replay rather than
    /// plain text concatenation.
    public static func isControlDelimiter(terminator: String, swallowed: SwallowedKey) -> Bool {
        let keyCode = Int(swallowed.keyCode)
        if keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter || keyCode == kVK_Tab {
            return true
        }
        if terminator.isEmpty {
            return true
        }
        for scalar in terminator.unicodeScalars {
            if scalar == "\r" || scalar == "\n" || scalar == "\t"
                || scalar.properties.generalCategory == .control {
                return true
            }
        }
        return false
    }

    public static func plan(
        delimiterMode: ExpansionDelimiterMode,
        terminator: String,
        swallowed: SwallowedKey,
        baseTextUTF16Length: Int,
        cursorOffset: Int?,
        trailingKeys: [String],
        isImageSnippet: Bool = false
    ) -> DelimiterReplayPlan {
        guard delimiterMode.keepsDelimiter, !terminator.isEmpty, swallowed.didSwallow else {
            return .none
        }
        if isImageSnippet {
            return .replaySwallowedKey
        }
        if isControlDelimiter(terminator: terminator, swallowed: swallowed) {
            return .replaySwallowedKey
        }
        let hasActiveCursorOffset = InjectionPlanner.needsCursorHID(
            cursorOffset: cursorOffset,
            totalUTF16Length: baseTextUTF16Length
        )
        if hasActiveCursorOffset || !trailingKeys.isEmpty {
            return .replaySwallowedKey
        }
        return .appendToText(terminator)
    }
}
