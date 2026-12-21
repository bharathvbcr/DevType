import AppKit
import Carbon.HIToolbox
import ExpanderEngine

/// Contract for modal sheet controllers that can report whether they have unsaved edits.
protocol ModalSheetDirtyStateChecking: AnyObject {
    var hasUnsavedChanges: Bool { get }
}

/// Result of routing a key-equivalent event through `ModalSheetKeyboardPolicy`.
enum ModalSheetKeyResolution: Equatable {
    /// The policy handled the key event; `performKeyEquivalent(with:)` must return `true`.
    case handled
    /// Active IME marked text or a natively activable control owns this keystroke;
    /// `performKeyEquivalent(with:)` must return `false` without calling `super` so
    /// default/cancel button key equivalents cannot steal it.
    case deferToTextInput
    /// The policy does not intercept this key; forward to `super.performKeyEquivalent(with:)`.
    case passthrough
}

/// Modifier-scoped and quick-pick shortcuts recognized by floating-panel policies.
enum ModalSheetShortcut: Equatable {
    case quickPick(Int)
    case retry
    case copyAll
    case replaceAndCopy
    case toggleActions
    case copyItem
    case editItem
    case duplicateItem
    case deleteItem
    case togglePreview
    case toggleDiff
    case toggleDiffMode
}

/// Shortcut families enabled on a `ModalSheetKeyboardPolicy`.
enum ModalSheetShortcutKind: Hashable {
    case commandDigits
    case retry
    case copyAll
    case optionReturnReplaceAndCopy
    case toggleActions
    case commandReturnCopyItem
    case editItem
    case duplicateItem
    case deleteItemInPopover
    case togglePreview
    case toggleDiff
    case toggleDiffMode
}

/// Callbacks wired by a modal sheet window or panel for `ModalSheetKeyboardPolicy`.
struct ModalSheetKeyboardHandlers {
    var submit: (() -> Void)?
    var submitWithEvent: ((NSEvent) -> Bool)?
    var cancel: (() -> Void)?
    var cancelInlineEdit: (() -> Bool)?
    var inlineReturnAction: ((NSControl) -> Bool)?
    var willActivateControl: ((NSControl, NSEvent) -> Void)?
    var shortcut: ((ModalSheetShortcut, NSEvent) -> Bool)?
    var moveSelection: ((Int) -> Bool)?
    var isEditingTextField: (() -> Bool)?
    var isModalPopoverOpen: (() -> Bool)?
    var dismissModalPopover: (() -> Void)?
    var moveModalPopoverSelection: ((Int) -> Void)?
    var commitModalPopoverSelection: (() -> Void)?

    init(
        submit: (() -> Void)? = nil,
        submitWithEvent: ((NSEvent) -> Bool)? = nil,
        cancel: (() -> Void)? = nil,
        cancelInlineEdit: (() -> Bool)? = nil,
        inlineReturnAction: ((NSControl) -> Bool)? = nil,
        willActivateControl: ((NSControl, NSEvent) -> Void)? = nil,
        shortcut: ((ModalSheetShortcut, NSEvent) -> Bool)? = nil,
        moveSelection: ((Int) -> Bool)? = nil,
        isEditingTextField: (() -> Bool)? = nil,
        isModalPopoverOpen: (() -> Bool)? = nil,
        dismissModalPopover: (() -> Void)? = nil,
        moveModalPopoverSelection: ((Int) -> Void)? = nil,
        commitModalPopoverSelection: (() -> Void)? = nil
    ) {
        self.submit = submit
        self.submitWithEvent = submitWithEvent
        self.cancel = cancel
        self.cancelInlineEdit = cancelInlineEdit
        self.inlineReturnAction = inlineReturnAction
        self.willActivateControl = willActivateControl
        self.shortcut = shortcut
        self.moveSelection = moveSelection
        self.isEditingTextField = isEditingTextField
        self.isModalPopoverOpen = isModalPopoverOpen
        self.dismissModalPopover = dismissModalPopover
        self.moveModalPopoverSelection = moveModalPopoverSelection
        self.commitModalPopoverSelection = commitModalPopoverSelection
    }
}

/// Actions dispatched by a searchable palette's `NSTextFieldDelegate` command handler.
struct ModalSheetPaletteActions {
    let moveSelection: (Int) -> Void
    let commit: () -> Void
    let cancel: () -> Void
}

/// Declarative keyboard, IME, and Escape routing policy shared by modal authoring sheets
/// and floating spotlight panels.
///
/// Centralizes five macOS AppKit rules that otherwise drift across individual panels:
/// 1. Active IME composition (`NSTextInputClient.hasMarkedText()`) always takes precedence over
///    Return, Escape, digit quick-picks, and palette navigation keys.
/// 2. Plain Return inside a multi-line `NSTextView` inserts a newline, plain Return inside
///    a registered inline-action field runs only that field's action without dismissing, and
///    plain Return on focused `NSButton`, `NSPopUpButton`, or `NSSegmentedControl` controls
///    respects native control activation when enabled.
/// 3. Modifier masks ignore transient flags (`.capsLock`, `.numericPad`, `.function`) so
///    shortcuts stay reliable with Caps Lock enabled or when using the numeric keypad.
/// 4. `⌘Return` / `⌘Enter` submits form sheets from any focused control, while floating
///    panels route modifier-scoped shortcuts declaratively through `supportedShortcuts`.
/// 5. Escape cancels active modal popovers or inline editing before dismissing the panel.
struct ModalSheetKeyboardPolicy: Equatable {
    enum ReturnBehavior: Equatable {
        /// Plain Return triggers the sheet's default button unless a multi-line `NSTextView`
        /// or registered inline-action field holds focus.
        case formDefault
        /// Plain Return commits the active palette selection directly.
        case paletteCommit
        /// Plain Return is left to the focused control.
        case controlDefault
    }

    private enum KeyCode {
        static let returnKey = UInt16(kVK_Return)
        static let keypadEnter = UInt16(kVK_ANSI_KeypadEnter)
        static let space = UInt16(kVK_Space)
        static let escape = UInt16(kVK_Escape)
        static let upArrow = UInt16(kVK_UpArrow)
        static let downArrow = UInt16(kVK_DownArrow)
        static let deleteKey = UInt16(kVK_Delete)
        static let keyR = UInt16(kVK_ANSI_R)
        static let keyC = UInt16(kVK_ANSI_C)
        static let keyK = UInt16(kVK_ANSI_K)
        static let keyE = UInt16(kVK_ANSI_E)
        static let keyD = UInt16(kVK_ANSI_D)
        static let keyY = UInt16(kVK_ANSI_Y)
    }

    private static let digitKeyCodes: [UInt16: Int] = [
        UInt16(kVK_ANSI_1): 1, UInt16(kVK_ANSI_2): 2, UInt16(kVK_ANSI_3): 3,
        UInt16(kVK_ANSI_4): 4, UInt16(kVK_ANSI_5): 5, UInt16(kVK_ANSI_6): 6,
        UInt16(kVK_ANSI_7): 7, UInt16(kVK_ANSI_8): 8, UInt16(kVK_ANSI_9): 9,
        UInt16(kVK_ANSI_Keypad1): 1, UInt16(kVK_ANSI_Keypad2): 2, UInt16(kVK_ANSI_Keypad3): 3,
        UInt16(kVK_ANSI_Keypad4): 4, UInt16(kVK_ANSI_Keypad5): 5, UInt16(kVK_ANSI_Keypad6): 6,
        UInt16(kVK_ANSI_Keypad7): 7, UInt16(kVK_ANSI_Keypad8): 8, UInt16(kVK_ANSI_Keypad9): 9
    ]

    /// Modifier flags that carry shortcut semantics, masking out `.capsLock`, `.numericPad`,
    /// and `.function`.
    static let significantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection(significantModifiers)
    }

    /// Returns `true` when `keyCode` + `modifierFlags` represent an unmodified Escape press
    /// (ignoring transient flags like `.capsLock`, `.numericPad`, and `.function`) or `⌘.`.
    static func isCancelKeyEquivalent(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        let flags = normalizedModifiers(modifierFlags)
        if keyCode == KeyCode.escape, flags.isEmpty {
            return true
        }
        if flags == .command, charactersIgnoringModifiers == "." {
            return true
        }
        return false
    }

    static func isCancelKeyEquivalent(_ event: NSEvent) -> Bool {
        isCancelKeyEquivalent(
            keyCode: event.keyCode,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            modifierFlags: event.modifierFlags
        )
    }

    /// Returns `true` when `keyCode` + `modifierFlags` represent an unmodified Space, Return,
    /// or Keypad Enter press (ignoring transient flags like `.capsLock`, `.numericPad`, and `.function`).
    static func isActivationKey(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        let flags = normalizedModifiers(modifierFlags)
        guard flags.isEmpty else { return false }
        return keyCode == KeyCode.space
            || keyCode == KeyCode.returnKey
            || keyCode == KeyCode.keypadEnter
    }

    static func isActivationKey(_ event: NSEvent) -> Bool {
        isActivationKey(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
    }

    var returnBehavior: ReturnBehavior
    var multilineReturnInsertsNewline: Bool
    var plainReturnRoutesToInlineActionFields: Bool
    var commandReturnSubmits: Bool
    var escapeCancelsInlineEditBeforeDismiss: Bool
    var escapeDismissesSheet: Bool
    var respectsIMEMarkedText: Bool
    var passthroughActivableControlReturn: Bool = false
    var allowBareDigitQuickPickWhenNotEditing: Bool = false
    var supportedShortcuts: Set<ModalSheetShortcutKind> = []
    var trapsKeysWhenModalPopoverOpen: Bool = false
    var handlesArrowNavigation: Bool = false

    /// Standard form sheet with optional multi-line editors and inline-action fields.
    static let form = ModalSheetKeyboardPolicy(
        returnBehavior: .formDefault,
        multilineReturnInsertsNewline: true,
        plainReturnRoutesToInlineActionFields: true,
        commandReturnSubmits: true,
        escapeCancelsInlineEditBeforeDismiss: false,
        escapeDismissesSheet: true,
        respectsIMEMarkedText: true
    )

    /// Searchable keyboard palette (↑/↓ navigate, Return commits, Esc dismisses, IME-safe).
    static let palette = ModalSheetKeyboardPolicy(
        returnBehavior: .paletteCommit,
        multilineReturnInsertsNewline: false,
        plainReturnRoutesToInlineActionFields: false,
        commandReturnSubmits: true,
        escapeCancelsInlineEditBeforeDismiss: false,
        escapeDismissesSheet: true,
        respectsIMEMarkedText: true
    )

    /// Windowed modal sheet with inline row editors where Escape cancels inline edit first.
    static let inlineEditableSheet = ModalSheetKeyboardPolicy(
        returnBehavior: .controlDefault,
        multilineReturnInsertsNewline: false,
        plainReturnRoutesToInlineActionFields: false,
        commandReturnSubmits: false,
        escapeCancelsInlineEditBeforeDismiss: true,
        escapeDismissesSheet: true,
        respectsIMEMarkedText: true
    )

    /// Floating AI preview panel: activable controls take Return natively, while `⌘R`, `⌘C`,
    /// `⌘D`, `⇧⌘D`, `⌥↩`, plain `↩`, and `⎋` route through the responder chain.
    static let aiPreview = ModalSheetKeyboardPolicy(
        returnBehavior: .paletteCommit,
        multilineReturnInsertsNewline: false,
        plainReturnRoutesToInlineActionFields: false,
        commandReturnSubmits: false,
        escapeCancelsInlineEditBeforeDismiss: false,
        escapeDismissesSheet: true,
        respectsIMEMarkedText: true,
        passthroughActivableControlReturn: true,
        supportedShortcuts: [.retry, .copyAll, .optionReturnReplaceAndCopy, .toggleDiff, .toggleDiffMode]
    )

    /// Floating AI action picker: IME-safe search & custom instruction fields, `⌘1`–`⌘9`
    /// quick-picks (bare `1`–`9` only when not editing any text field), and activable-control
    /// Return passthrough for Save Selection.
    static let aiActionPalette = ModalSheetKeyboardPolicy(
        returnBehavior: .paletteCommit,
        multilineReturnInsertsNewline: false,
        plainReturnRoutesToInlineActionFields: false,
        commandReturnSubmits: false,
        escapeCancelsInlineEditBeforeDismiss: false,
        escapeDismissesSheet: true,
        respectsIMEMarkedText: true,
        passthroughActivableControlReturn: true,
        allowBareDigitQuickPickWhenNotEditing: true,
        supportedShortcuts: [.commandDigits],
        handlesArrowNavigation: true
    )

    /// Floating inline search palette: IME-safe search, `⌘1`–`⌘9`, `⌘K`, `⌘Y`, `⌘↩`, `⌘E`, `⌘D`,
    /// `⌘⌫`, activable-control Return passthrough for Actions, and modal popover key trapping.
    static let inlineSearchPalette = ModalSheetKeyboardPolicy(
        returnBehavior: .paletteCommit,
        multilineReturnInsertsNewline: false,
        plainReturnRoutesToInlineActionFields: false,
        commandReturnSubmits: false,
        escapeCancelsInlineEditBeforeDismiss: false,
        escapeDismissesSheet: true,
        respectsIMEMarkedText: true,
        passthroughActivableControlReturn: true,
        supportedShortcuts: [
            .commandDigits,
            .toggleActions,
            .togglePreview,
            .commandReturnCopyItem,
            .editItem,
            .duplicateItem,
            .deleteItemInPopover
        ],
        trapsKeysWhenModalPopoverOpen: true,
        handlesArrowNavigation: true
    )

    /// Returns `true` when the window's active first responder is composing IME marked text.
    static func hasMarkedText(in window: NSWindow) -> Bool {
        if let client = window.firstResponder as? NSTextInputClient {
            return client.hasMarkedText()
        }
        return false
    }

    /// Returns `true` when `responder` is an activable AppKit control (`NSButton`,
    /// `NSPopUpButton`, or `NSSegmentedControl`).
    static func isActivableControl(_ responder: NSResponder?) -> Bool {
        switch responder {
        case is NSPopUpButton, is NSButton, is NSSegmentedControl:
            return true
        default:
            return false
        }
    }

    /// Returns `true` when `window` currently has an editable `NSTextView` (including a text
    /// field's active field editor) as first responder.
    static func isEditingText(in window: NSWindow) -> Bool {
        if let textView = window.firstResponder as? NSTextView, textView.isEditable {
            return true
        }
        return false
    }

    /// Resolves the focused `NSControl`, unwrapping AppKit's field editor to its delegate control.
    static func focusedControl(in window: NSWindow) -> NSControl? {
        if let control = window.firstResponder as? NSControl {
            return control
        }
        if let textView = window.firstResponder as? NSTextView,
           textView.isFieldEditor,
           let control = textView.delegate as? NSControl {
            return control
        }
        return nil
    }

    private static func quickPickDigit(from event: NSEvent) -> Int? {
        if let digit = digitKeyCodes[event.keyCode] {
            return digit
        }
        if let chars = event.charactersIgnoringModifiers,
           let digit = Int(chars),
           (1...9).contains(digit) {
            return digit
        }
        return nil
    }

    private static func matchesKey(_ event: NSEvent, character: String, keyCode: UInt16) -> Bool {
        if event.charactersIgnoringModifiers?.lowercased() == character {
            return true
        }
        return event.keyCode == keyCode
    }

    private func resolveModalPopoverEvent(
        _ event: NSEvent,
        significant: NSEvent.ModifierFlags,
        handlers: ModalSheetKeyboardHandlers
    ) -> ModalSheetKeyResolution {
        let code = event.keyCode
        let isReturn = code == KeyCode.returnKey || code == KeyCode.keypadEnter

        if supportedShortcuts.contains(.toggleActions),
           significant == .command,
           Self.matchesKey(event, character: "k", keyCode: KeyCode.keyK) {
            handlers.dismissModalPopover?()
            return .handled
        }

        if code == KeyCode.escape, significant.isEmpty {
            handlers.dismissModalPopover?()
            return .handled
        }

        if code == KeyCode.upArrow, significant.isEmpty {
            handlers.moveModalPopoverSelection?(-1)
            return .handled
        }

        if code == KeyCode.downArrow, significant.isEmpty {
            handlers.moveModalPopoverSelection?(1)
            return .handled
        }

        if isReturn {
            if significant.isEmpty {
                handlers.commitModalPopoverSelection?()
                return .handled
            }
            if supportedShortcuts.contains(.commandReturnCopyItem), significant == .command {
                _ = handlers.shortcut?(.copyItem, event)
                return .handled
            }
            return .handled
        }

        if significant == .command {
            if supportedShortcuts.contains(.editItem),
               Self.matchesKey(event, character: "e", keyCode: KeyCode.keyE) {
                _ = handlers.shortcut?(.editItem, event)
                return .handled
            }
            if supportedShortcuts.contains(.duplicateItem),
               Self.matchesKey(event, character: "d", keyCode: KeyCode.keyD) {
                _ = handlers.shortcut?(.duplicateItem, event)
                return .handled
            }
            if supportedShortcuts.contains(.deleteItemInPopover), code == KeyCode.deleteKey {
                _ = handlers.shortcut?(.deleteItem, event)
                return .handled
            }
        }

        // Trap every other keystroke while the modal popover is open so nothing leaks into
        // an underlying search field or table.
        return .handled
    }

    /// Evaluates a key-equivalent event against this policy for `window`.
    func resolveKeyEquivalent(
        _ event: NSEvent,
        in window: NSWindow,
        handlers: ModalSheetKeyboardHandlers
    ) -> ModalSheetKeyResolution {
        guard event.type == .keyDown else { return .passthrough }
        if let eventWindow = event.window, eventWindow !== window {
            return .passthrough
        }

        let significant = Self.normalizedModifiers(event.modifierFlags)
        let hasMarkedText = respectsIMEMarkedText && Self.hasMarkedText(in: window)
        let code = event.keyCode
        let isReturn = code == KeyCode.returnKey || code == KeyCode.keypadEnter

        if trapsKeysWhenModalPopoverOpen, handlers.isModalPopoverOpen?() == true {
            return resolveModalPopoverEvent(event, significant: significant, handlers: handlers)
        }

        if supportedShortcuts.contains(.toggleActions),
           significant == .command,
           Self.matchesKey(event, character: "k", keyCode: KeyCode.keyK),
           handlers.shortcut?(.toggleActions, event) == true {
            return .handled
        }

        if supportedShortcuts.contains(.togglePreview),
           significant == .command,
           Self.matchesKey(event, character: "y", keyCode: KeyCode.keyY),
           handlers.shortcut?(.togglePreview, event) == true {
            return .handled
        }

        if supportedShortcuts.contains(.retry),
           significant == .command,
           Self.matchesKey(event, character: "r", keyCode: KeyCode.keyR),
           handlers.shortcut?(.retry, event) == true {
            return .handled
        }

        if supportedShortcuts.contains(.copyAll),
           significant == .command,
           Self.matchesKey(event, character: "c", keyCode: KeyCode.keyC),
           handlers.shortcut?(.copyAll, event) == true {
            return .handled
        }

        if supportedShortcuts.contains(.editItem),
           significant == .command,
           Self.matchesKey(event, character: "e", keyCode: KeyCode.keyE),
           handlers.shortcut?(.editItem, event) == true {
            return .handled
        }

        if supportedShortcuts.contains(.duplicateItem),
           significant == .command,
           Self.matchesKey(event, character: "d", keyCode: KeyCode.keyD),
           handlers.shortcut?(.duplicateItem, event) == true {
            return .handled
        }

        if supportedShortcuts.contains(.toggleDiff),
           significant == .command,
           Self.matchesKey(event, character: "d", keyCode: KeyCode.keyD),
           handlers.shortcut?(.toggleDiff, event) == true {
            return .handled
        }

        if supportedShortcuts.contains(.toggleDiffMode),
           significant == [.command, .shift],
           Self.matchesKey(event, character: "d", keyCode: KeyCode.keyD),
           handlers.shortcut?(.toggleDiffMode, event) == true {
            return .handled
        }

        if let digit = Self.quickPickDigit(from: event) {
            if supportedShortcuts.contains(.commandDigits), significant == .command {
                if hasMarkedText {
                    return .deferToTextInput
                }
                if handlers.shortcut?(.quickPick(digit - 1), event) == true {
                    return .handled
                }
            } else if allowBareDigitQuickPickWhenNotEditing, significant.isEmpty {
                if hasMarkedText {
                    return .deferToTextInput
                }
                let isEditing = (handlers.isEditingTextField?() ?? false) || Self.isEditingText(in: window)
                if !isEditing, handlers.shortcut?(.quickPick(digit - 1), event) == true {
                    return .handled
                }
            }
        }

        if handlesArrowNavigation,
           significant.isEmpty,
           code == KeyCode.upArrow || code == KeyCode.downArrow {
            if hasMarkedText {
                return .deferToTextInput
            }
            let delta = code == KeyCode.upArrow ? -1 : 1
            if handlers.moveSelection?(delta) == true {
                return .handled
            }
            return .passthrough
        }

        if isReturn {
            if hasMarkedText {
                return .deferToTextInput
            }
            if supportedShortcuts.contains(.optionReturnReplaceAndCopy),
               significant == .option,
               handlers.shortcut?(.replaceAndCopy, event) == true {
                return .handled
            }
            if significant == .command {
                if supportedShortcuts.contains(.commandReturnCopyItem),
                   handlers.shortcut?(.copyItem, event) == true {
                    return .handled
                }
                if commandReturnSubmits, let submit = handlers.submit {
                    submit()
                    return .handled
                }
            }
            if significant.isEmpty {
                if passthroughActivableControlReturn, Self.isActivableControl(window.firstResponder) {
                    if window.firstResponder is NSPopUpButton || window.firstResponder is NSSegmentedControl {
                        return .deferToTextInput
                    }
                    if let button = window.firstResponder as? NSButton, button.isEnabled {
                        handlers.willActivateControl?(button, event)
                        button.performClick(nil)
                        return .handled
                    }
                    return .deferToTextInput
                }
                if multilineReturnInsertsNewline,
                   let textView = window.firstResponder as? NSTextView,
                   !textView.isFieldEditor,
                   textView.isEditable {
                    textView.insertNewline(nil)
                    return .handled
                }
                if plainReturnRoutesToInlineActionFields,
                   let control = Self.focusedControl(in: window),
                   handlers.inlineReturnAction?(control) == true {
                    return .handled
                }
                if returnBehavior == .paletteCommit {
                    if let submitWithEvent = handlers.submitWithEvent {
                        return submitWithEvent(event) ? .handled : .passthrough
                    }
                    if let submit = handlers.submit {
                        submit()
                        return .handled
                    }
                }
            }
            return .passthrough
        }

        if code == KeyCode.escape, significant.isEmpty {
            if hasMarkedText {
                return .deferToTextInput
            }
            if escapeCancelsInlineEditBeforeDismiss, handlers.cancelInlineEdit?() == true {
                return .handled
            }
            if escapeDismissesSheet, let cancel = handlers.cancel {
                cancel()
                return .handled
            }
        }

        return .passthrough
    }

    /// Evaluates a responder `cancelOperation(_:)` call against this policy for `window`.
    func resolveCancelOperation(
        in window: NSWindow,
        handlers: ModalSheetKeyboardHandlers
    ) -> Bool {
        if respectsIMEMarkedText && Self.hasMarkedText(in: window) {
            return false
        }
        if trapsKeysWhenModalPopoverOpen, handlers.isModalPopoverOpen?() == true {
            handlers.dismissModalPopover?()
            return true
        }
        if escapeCancelsInlineEditBeforeDismiss, handlers.cancelInlineEdit?() == true {
            return true
        }
        if escapeDismissesSheet, let cancel = handlers.cancel {
            cancel()
            return true
        }
        return false
    }

    /// Shared IME-safe command dispatcher for searchable palette text fields.
    func dispatchPaletteCommand(
        _ commandSelector: Selector,
        in inputClient: NSTextInputClient?,
        actions: ModalSheetPaletteActions
    ) -> Bool {
        if respectsIMEMarkedText, inputClient?.hasMarkedText() == true {
            return false
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            actions.moveSelection(-1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            actions.moveSelection(1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            guard returnBehavior == .paletteCommit else { return false }
            actions.commit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            guard escapeDismissesSheet else { return false }
            actions.cancel()
            return true
        }
        return false
    }

    /// Shared Tab / Shift-Tab / Option-Tab handler for multi-line form `NSTextView` editors.
    ///
    /// - Tab runs `FormMultilineTextView.beforeTabTraversal` when present; if unhandled, it
    ///   advances focus along the window's key-view loop without inserting a tab character,
    ///   unless the view opts into `plainTabInsertsLiteralTab` (then plain Tab inserts a tab and
    ///   Control-Tab still advances focus).
    /// - Shift-Tab reverses focus along the window's key-view loop.
    /// - Option-Tab (`insertTabIgnoringFieldEditor(_:)`, or `insertTab(_:)` with `.option`)
    ///   inserts a literal tab character when `textView.isEditable` is `true`.
    /// - Active IME marked text (`hasMarkedText()`) always takes precedence and returns `false`.
    @discardableResult
    static func handleFormTextViewTabCommand(
        _ commandSelector: Selector,
        in textView: NSTextView,
        modifierFlags: NSEvent.ModifierFlags? = NSApp.currentEvent?.modifierFlags
    ) -> Bool {
        if textView.hasMarkedText() {
            return false
        }
        let significant = (modifierFlags ?? []).intersection([.command, .option, .control, .shift])

        if commandSelector == #selector(NSResponder.insertTabIgnoringFieldEditor(_:)) {
            if textView.isEditable {
                textView.insertText("\t", replacementRange: textView.selectedRange())
            }
            return true
        }
        if commandSelector == #selector(NSResponder.insertTab(_:)) {
            if significant == .option {
                if textView.isEditable {
                    textView.insertText("\t", replacementRange: textView.selectedRange())
                }
                return true
            }
            if let formTextView = textView as? FormMultilineTextView {
                if formTextView.beforeTabTraversal?(formTextView) == true {
                    return true
                }
                if formTextView.plainTabInsertsLiteralTab, significant.isEmpty {
                    if textView.isEditable {
                        textView.insertText("\t", replacementRange: textView.selectedRange())
                    }
                    return true
                }
            }
            textView.window?.selectNextKeyView(textView)
            return true
        }
        if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
            textView.window?.selectPreviousKeyView(textView)
            return true
        }
        return false
    }
}

enum RichTextFormattingCommand: Equatable {
    case bold
    case italic
    case underline
}

/// Multi-line form `NSTextView` that traverses the window's key-view loop on Tab / Shift-Tab,
/// inserts a literal tab on Option-Tab (when editable), and defers to active IME marked text.
class FormMultilineTextView: NSTextView {
    /// Optional hook invoked on plain Tab after the IME marked-text check and before advancing
    /// focus along the key-view loop. Return `true` to consume Tab (e.g. stepping through macro
    /// placeholders); return `false` to advance focus to the next key view.
    var beforeTabTraversal: ((FormMultilineTextView) -> Bool)?

    /// When `true`, an unmodified Tab not consumed by `beforeTabTraversal` inserts a literal tab
    /// instead of advancing focus. For editors whose content legitimately needs tab characters
    /// (snippet bodies); Shift-Tab, Control-Tab and Option-Tab keep their form behaviour.
    var plainTabInsertsLiteralTab = false

    /// Optional hook invoked when `isRichText` is enabled and the user pastes or drops content
    /// onto the text view. Return `true` when the hook handled or rejected the pasteboard payload.
    var onValidatedRichTextPaste: ((NSPasteboard, NSRange) -> Bool)?

    /// Optional hook invoked when `isRichText` and `isEditable` are enabled and the user presses
    /// a formatting key equivalent (`⌘B`, `⌘I`, `⌘U`). Return `true` when handled.
    var onRichTextFormattingKeyEquivalent: ((RichTextFormattingCommand) -> Bool)?

    /// Optional hook invoked from `performKeyEquivalent(with:)` while this view holds focus
    /// (or is detached in unit tests). Return `true` when the key equivalent was handled.
    var onPerformKeyEquivalent: ((NSEvent) -> Bool)?

    /// Optional hook invoked from `menu(for:)` so controllers can prepend contextual actions
    /// (such as editing a fill-in macro at the caret).
    var onBuildContextMenu: ((NSEvent, NSMenu) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let isFocused = window == nil || window?.firstResponder === self
        if isFocused,
           onPerformKeyEquivalent?(event) == true {
            return true
        }
        if isRichText,
           isEditable,
           isFocused,
           let onRichTextFormattingKeyEquivalent,
           let command = Self.richTextFormattingCommand(for: event),
           onRichTextFormattingKeyEquivalent(command) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let baseMenu = super.menu(for: event) ?? NSMenu()
        onBuildContextMenu?(event, baseMenu)
        return baseMenu
    }

    static func richTextFormattingCommand(for event: NSEvent) -> RichTextFormattingCommand? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers == .command else { return nil }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "b":
            return .bold
        case "i":
            return .italic
        case "u":
            return .underline
        default:
            return nil
        }
    }

    override func paste(_ sender: Any?) {
        if isRichText,
           let onValidatedRichTextPaste,
           onValidatedRichTextPaste(NSPasteboard.general, selectedRange()) {
            return
        }
        super.paste(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if isRichText,
           let onValidatedRichTextPaste,
           onValidatedRichTextPaste(sender.draggingPasteboard, selectedRange()) {
            return true
        }
        return super.performDragOperation(sender)
    }

    /// Configures a borderless, transparent `NSScrollView` paired with an existing
    /// `FormMultilineTextView` (or subclass such as `FocusObservableTextView`), enforcing
    /// viewport width tracking and a caller-supplied accessibility label.
    static func makeScrollableEditor<TextView: FormMultilineTextView>(
        textView: TextView,
        accessibilityLabel: String,
        initialText: String = "",
        isEditable: Bool = true,
        isRichText: Bool = false,
        fontStyle: DevTypeTextStyle = .callout,
        fontFamily: DevTypeFontFamily = .system,
        textContainerInset: NSSize = NSSize(width: 6, height: 6),
        initialContainerWidth: CGFloat = 400,
        autohidesScrollers: Bool = true,
        delegate: NSTextViewDelegate? = nil,
        beforeTabTraversal: ((FormMultilineTextView) -> Bool)? = nil
    ) -> (scrollView: NSScrollView, textView: TextView) {
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = autohidesScrollers
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.isRichText = isRichText
        textView.dtBindFont(style: fontStyle, family: fontFamily)
        textView.textColor = DevTypeTheme.textPrimary
        textView.backgroundColor = .clear
        textView.insertionPointColor = DevTypeTheme.accentBright
        textView.string = initialText
        textView.delegate = delegate
        textView.textContainerInset = textContainerInset
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: initialContainerWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        textView.beforeTabTraversal = beforeTabTraversal
        textView.setAccessibilityLabel(accessibilityLabel)
        scrollView.documentView = textView

        return (scrollView, textView)
    }

    /// Constructs and configures a borderless, transparent `NSScrollView` paired with a new
    /// `FormMultilineTextView`, enforcing viewport width tracking and a caller-supplied
    /// accessibility label.
    static func makeScrollableEditor(
        accessibilityLabel: String,
        initialText: String = "",
        isEditable: Bool = true,
        isRichText: Bool = false,
        fontStyle: DevTypeTextStyle = .callout,
        fontFamily: DevTypeFontFamily = .system,
        textContainerInset: NSSize = NSSize(width: 6, height: 6),
        initialContainerWidth: CGFloat = 400,
        autohidesScrollers: Bool = true,
        delegate: NSTextViewDelegate? = nil,
        beforeTabTraversal: ((FormMultilineTextView) -> Bool)? = nil
    ) -> (scrollView: NSScrollView, textView: FormMultilineTextView) {
        makeScrollableEditor(
            textView: FormMultilineTextView(),
            accessibilityLabel: accessibilityLabel,
            initialText: initialText,
            isEditable: isEditable,
            isRichText: isRichText,
            fontStyle: fontStyle,
            fontFamily: fontFamily,
            textContainerInset: textContainerInset,
            initialContainerWidth: initialContainerWidth,
            autohidesScrollers: autohidesScrollers,
            delegate: delegate,
            beforeTabTraversal: beforeTabTraversal
        )
    }

    override func insertTab(_ sender: Any?) {
        if ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
            #selector(NSResponder.insertTab(_:)),
            in: self
        ) {
            return
        }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
            #selector(NSResponder.insertBacktab(_:)),
            in: self
        ) {
            return
        }
        super.insertBacktab(sender)
    }

    override func insertTabIgnoringFieldEditor(_ sender: Any?) {
        if ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
            #selector(NSResponder.insertTabIgnoringFieldEditor(_:)),
            in: self
        ) {
            return
        }
        super.insertTabIgnoringFieldEditor(sender)
    }
}

/// Weak box used by policy-backed windows and panels to track inline-action controls without
/// retaining them past view teardown.
final class WeakModalActionControl {
    weak var control: NSControl?

    init(_ control: NSControl) {
        self.control = control
    }
}

/// Policy-backed `NSWindow` for titled modal sheets such as `SnippetConflictResolverSheet`.
class ModalSheetWindow: NSWindow {
    var keyboardPolicy: ModalSheetKeyboardPolicy = .inlineEditableSheet
    var submitHandler: (() -> Void)?
    var cancelHandler: (() -> Void)?
    var inlineCancelHandler: (() -> Bool)?
    private var inlineActionControls: [WeakModalActionControl] = []

    func registerInlineReturnAction(for control: NSControl) {
        inlineActionControls.removeAll { $0.control == nil }
        guard !inlineActionControls.contains(where: { $0.control === control }) else { return }
        inlineActionControls.append(WeakModalActionControl(control))
    }

    private func makeHandlers() -> ModalSheetKeyboardHandlers {
        ModalSheetKeyboardHandlers(
            submit: submitHandler,
            cancel: cancelHandler,
            cancelInlineEdit: inlineCancelHandler,
            inlineReturnAction: { [weak self] control in
                guard let self else { return false }
                self.inlineActionControls.removeAll { $0.control == nil }
                guard self.inlineActionControls.contains(where: { $0.control === control }) else {
                    return false
                }
                if let action = control.action {
                    control.sendAction(action, to: control.target)
                }
                return true
            }
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        switch keyboardPolicy.resolveKeyEquivalent(event, in: self, handlers: makeHandlers()) {
        case .handled:
            return true
        case .deferToTextInput:
            return false
        case .passthrough:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if keyboardPolicy.resolveCancelOperation(in: self, handlers: makeHandlers()) {
            return
        }
        super.cancelOperation(sender)
    }
}

/// Centralized presenter for modal authoring sheets.
///
/// Owns single-instance locking, sheet vs. standalone presentation, close observation,
/// deferred controller lifetime on dismissal, and automatic weak capture/restoration of
/// `hostWindow.firstResponder`.
final class ModalSheetPresenter {
    private final class Session {
        let window: NSWindow
        let controller: AnyObject?
        weak var hostWindow: NSWindow?
        weak var previousFirstResponder: NSResponder?
        let hostWasVisibleAtPresent: Bool
        let teardown: (() -> Void)?
        let onExternalClose: (() -> Void)?
        var closeObserver: NSObjectProtocol?
        var isConfirmingDiscard = false

        init(
            window: NSWindow,
            controller: AnyObject?,
            hostWindow: NSWindow?,
            previousFirstResponder: NSResponder?,
            hostWasVisibleAtPresent: Bool,
            teardown: (() -> Void)?,
            onExternalClose: (() -> Void)?
        ) {
            self.window = window
            self.controller = controller
            self.hostWindow = hostWindow
            self.previousFirstResponder = previousFirstResponder
            self.hostWasVisibleAtPresent = hostWasVisibleAtPresent
            self.teardown = teardown
            self.onExternalClose = onExternalClose
        }
    }

    private let context: String
    private var activeSession: Session?

    init(context: String) {
        self.context = context
    }

    var isOpen: Bool { activeSession != nil }
    var isConfirmingDiscard: Bool { activeSession?.isConfirmingDiscard ?? false }

    /// Whether the active session is the one presenting `controller`. Asynchronous completions
    /// check this before dismissing, so a stale completion never closes a newer sheet.
    func isPresenting(_ controller: AnyObject) -> Bool {
        guard let active = activeSession?.controller else { return false }
        return active === controller
    }

    /// Captures the responder to restore when a nested sheet dismisses, unwrapping a shared
    /// field editor to its owning control so restoration targets a stable view.
    static func captureFirstResponder(from hostWindow: NSWindow?) -> NSResponder? {
        guard let hostWindow else { return nil }
        if let control = ModalSheetKeyboardPolicy.focusedControl(in: hostWindow) {
            return control
        }
        return hostWindow.firstResponder
    }

    /// Presents `window` as a sheet on `hostWindow` (or centered standalone when `hostWindow`
    /// is `nil`). Returns `false` if a session is already active on this presenter.
    @discardableResult
    func present(
        window: NSWindow,
        controller: AnyObject?,
        from hostWindow: NSWindow?,
        teardown: (() -> Void)? = nil,
        onExternalClose: (() -> Void)? = nil,
        initialFocus: (() -> Void)? = nil
    ) -> Bool {
        guard activeSession == nil else { return false }

        let session = Session(
            window: window,
            controller: controller,
            hostWindow: hostWindow,
            previousFirstResponder: Self.captureFirstResponder(from: hostWindow),
            hostWasVisibleAtPresent: hostWindow?.isVisible ?? false,
            teardown: teardown,
            onExternalClose: onExternalClose
        )
        session.closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak session] _ in
            guard let self, let session, self.activeSession === session else { return }
            self.finishSession(session, closeWindow: false, afterDismiss: session.onExternalClose)
        }
        activeSession = session

        if let hostWindow {
            hostWindow.beginSheet(window, completionHandler: nil)
        } else {
            window.center()
            WindowOrdering.makeKeyAndOrderFront(window, context: context)
            NSApp.activate(ignoringOtherApps: true)
        }
        initialFocus?()
        return true
    }

    /// Requests cancellation of the active sheet, guarding against accidental loss of unsaved edits.
    ///
    /// When the active controller conforms to `ModalSheetDirtyStateChecking` and reports
    /// `hasUnsavedChanges == true`, presents a localized destructive confirmation sheet attached
    /// to the active sheet window. Re-entrant cancel requests while a confirmation sheet is
    /// already visible are ignored.
    func requestCancel(
        loc: LocalizationManager = .shared,
        canDiscard: (() -> Bool)? = nil,
        afterDismiss: (() -> Void)? = nil
    ) {
        guard let session = activeSession else { return }
        guard !session.isConfirmingDiscard else { return }

        let isDirty = (session.controller as? ModalSheetDirtyStateChecking)?.hasUnsavedChanges ?? false
        if !isDirty {
            if canDiscard?() == false {
                return
            }
            finishSession(session, closeWindow: true, afterDismiss: afterDismiss)
            return
        }

        let editorResponder = Self.captureFirstResponder(from: session.window)
        session.isConfirmingDiscard = true
        DevTypeAlert.confirm(
            title: loc.s("editor.discardConfirm.title"),
            message: loc.s("editor.discardConfirm.message"),
            confirmTitle: loc.s("editor.discardConfirm.confirm"),
            cancelTitle: loc.s("editor.discardConfirm.cancel"),
            destructive: true,
            style: .warning,
            window: session.window,
            onCancel: { [weak self, weak session] in
                guard let self, let session, self.activeSession === session else { return }
                session.isConfirmingDiscard = false
                self.restoreEditorFocus(editorResponder, in: session.window)
            },
            onConfirm: { [weak self, weak session] in
                guard let self, let session, self.activeSession === session else { return }
                session.isConfirmingDiscard = false
                if canDiscard?() == false {
                    self.restoreEditorFocus(editorResponder, in: session.window)
                    return
                }
                self.finishSession(session, closeWindow: true, afterDismiss: afterDismiss)
            }
        )
    }

    /// Dismisses the active sheet, runs `afterDismiss`, and restores the host window's
    /// captured `firstResponder` unless `afterDismiss` explicitly moved focus.
    func dismiss(afterDismiss: (() -> Void)? = nil) {
        guard let session = activeSession else { return }
        finishSession(session, closeWindow: true, afterDismiss: afterDismiss)
    }

    private func finishSession(
        _ session: Session,
        closeWindow: Bool,
        afterDismiss: (() -> Void)?
    ) {
        if activeSession === session {
            activeSession = nil
        }
        if let observer = session.closeObserver {
            NotificationCenter.default.removeObserver(observer)
            session.closeObserver = nil
        }

        let controller = session.controller
        let host = session.hostWindow
        let previousResponder = session.previousFirstResponder
        let hostWasVisibleAtPresent = session.hostWasVisibleAtPresent

        session.teardown?()

        if closeWindow {
            if let host, session.window.isSheet {
                host.endSheet(session.window)
            }
            session.window.close()
        }

        let responderBeforeCallback = host?.firstResponder
        afterDismiss?()
        let responderAfterCallback = host?.firstResponder

        let commitMovedFocus = responderAfterCallback !== responderBeforeCallback
        if !commitMovedFocus {
            restoreHostFocus(
                previousResponder,
                in: host,
                hostWasVisibleAtPresent: hostWasVisibleAtPresent
            )
        }

        // Hold the controller for one runloop turn so closures owned by it do not deallocate
        // while their own body is still executing.
        if let controller {
            DispatchQueue.main.async { _ = controller }
        }
    }

    private func restoreEditorFocus(_ responder: NSResponder?, in window: NSWindow) {
        guard let responder else { return }
        guard window.attachedSheet == nil else { return }
        guard window.firstResponder !== responder else { return }
        if let view = responder as? NSView {
            guard view.window === window else { return }
        }
        window.makeFirstResponder(responder)
    }

    private func restoreHostFocus(
        _ responder: NSResponder?,
        in host: NSWindow?,
        hostWasVisibleAtPresent: Bool
    ) {
        guard let host, let responder else { return }
        if hostWasVisibleAtPresent && !host.isVisible {
            return
        }
        guard host.attachedSheet == nil else { return }
        guard host.firstResponder !== responder else { return }
        if let view = responder as? NSView {
            guard view.window === host else { return }
        }
        host.makeFirstResponder(responder)
    }
}

/// Reusable coordinator for `NSPopover` keyboard focus lifecycle.
///
/// Weakly captures the host window and its `firstResponder` on open, focuses the popover's first
/// eligible control when shown, and restores the captured host responder on close unless the
/// close was explicitly marked as a window handoff (such as opening Preferences).
final class PopoverFocusPresenter: NSObject, NSPopoverDelegate {
    private final class Session {
        let popover: NSPopover
        let contentViewController: NSViewController
        let focusCandidates: () -> [NSView]
        weak var hostWindow: NSWindow?
        weak var previousFirstResponder: NSResponder?
        let hostWasVisibleAtPresent: Bool
        var suppressFocusReturn = false
        let onDidClose: (() -> Void)?

        init(
            popover: NSPopover,
            contentViewController: NSViewController,
            focusCandidates: @escaping () -> [NSView],
            hostWindow: NSWindow?,
            previousFirstResponder: NSResponder?,
            hostWasVisibleAtPresent: Bool,
            onDidClose: (() -> Void)?
        ) {
            self.popover = popover
            self.contentViewController = contentViewController
            self.focusCandidates = focusCandidates
            self.hostWindow = hostWindow
            self.previousFirstResponder = previousFirstResponder
            self.hostWasVisibleAtPresent = hostWasVisibleAtPresent
            self.onDidClose = onDidClose
        }
    }

    private var activeSession: Session?

    var isOpen: Bool { activeSession != nil }
    var isShown: Bool { activeSession?.popover.isShown == true }
    var activeContentViewController: NSViewController? { activeSession?.contentViewController }
    var activePopover: NSPopover? { activeSession?.popover }

    /// Presents `contentViewController` inside an `NSPopover` anchored to `positioningView`.
    ///
    /// Captures the host window's `firstResponder` (falling back to `fallbackResponder` when the
    /// host window has no focused control), focuses the first eligible control returned by
    /// `focusCandidates`, and restores the captured host responder on close unless
    /// `close(handoffToAnotherWindow: true)` is called.
    @discardableResult
    func present(
        contentViewController: NSViewController,
        relativeTo positioningView: NSView,
        preferredEdge: NSRectEdge = .maxY,
        behavior: NSPopover.Behavior = .transient,
        animates: Bool = !DevTypeAccessibility.reduceMotion,
        fallbackResponder: NSResponder? = nil,
        focusCandidates: @escaping () -> [NSView],
        onDidClose: (() -> Void)? = nil
    ) -> NSPopover {
        if activeSession != nil {
            close(handoffToAnotherWindow: true)
        }

        let popover = NSPopover()
        popover.behavior = behavior
        popover.delegate = self
        popover.animates = animates
        popover.contentViewController = contentViewController

        let hostWindow = positioningView.window
        let captured = ModalSheetPresenter.captureFirstResponder(from: hostWindow)
        let previousResponder: NSResponder?
        if let captured, captured !== hostWindow {
            previousResponder = captured
        } else {
            previousResponder = fallbackResponder ?? captured
        }

        let session = Session(
            popover: popover,
            contentViewController: contentViewController,
            focusCandidates: focusCandidates,
            hostWindow: hostWindow,
            previousFirstResponder: previousResponder,
            hostWasVisibleAtPresent: hostWindow?.isVisible ?? false,
            onDidClose: onDidClose
        )
        activeSession = session

        if positioningView.window != nil {
            popover.show(
                relativeTo: positioningView.bounds,
                of: positioningView,
                preferredEdge: preferredEdge
            )
            _ = focusInitialControl(in: session)
        }
        return popover
    }

    /// Closes the active popover, restoring the captured host responder unless
    /// `handoffToAnotherWindow` is `true`.
    func close(handoffToAnotherWindow: Bool = false) {
        guard let session = activeSession else { return }
        session.suppressFocusReturn = handoffToAnotherWindow
        finishSession(session, closePopover: true)
    }

    func popoverDidShow(_ notification: Notification) {
        guard let session = activeSession else { return }
        if let shownPopover = notification.object as? NSPopover,
           shownPopover !== session.popover {
            return
        }
        focusInitialControlIfNeeded(in: session)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let session = activeSession else { return }
        if let closingPopover = notification.object as? NSPopover,
           closingPopover !== session.popover {
            return
        }
        finishSession(session, closePopover: false)
    }

    @discardableResult
    private func focusInitialControl(in session: Session) -> Bool {
        let candidates = session.focusCandidates()
        guard let popoverWindow = session.contentViewController.view.window else { return false }
        for candidate in candidates {
            guard candidate.window === popoverWindow else { continue }
            guard KeyViewLoopCoordinator.isEligible(candidate) else { continue }
            if popoverWindow.makeFirstResponder(candidate) {
                return true
            }
        }
        return false
    }

    private func focusInitialControlIfNeeded(in session: Session) {
        let candidates = session.focusCandidates()
        guard let popoverWindow = session.contentViewController.view.window else { return }
        if let current = ModalSheetPresenter.captureFirstResponder(from: popoverWindow) as? NSView,
           candidates.contains(where: { $0 === current }),
           KeyViewLoopCoordinator.isEligible(current) {
            return
        }
        _ = focusInitialControl(in: session)
    }

    private func finishSession(_ session: Session, closePopover: Bool) {
        if activeSession === session {
            activeSession = nil
        }
        session.popover.delegate = nil

        let hostWindow = session.hostWindow
        let previousResponder = session.previousFirstResponder
        let hostWasVisibleAtPresent = session.hostWasVisibleAtPresent
        let suppressFocusReturn = session.suppressFocusReturn
        let onDidClose = session.onDidClose
        let controller = session.contentViewController

        if closePopover, session.popover.isShown {
            session.popover.performClose(nil)
        }
        session.popover.contentViewController = nil

        if !suppressFocusReturn {
            restoreHostFocus(
                previousResponder,
                in: hostWindow,
                hostWasVisibleAtPresent: hostWasVisibleAtPresent
            )
        }

        onDidClose?()

        // Hold the content view controller for one runloop turn so closures owned by it do not
        // deallocate while their own body is still executing.
        DispatchQueue.main.async { _ = controller }
    }

    private func restoreHostFocus(
        _ responder: NSResponder?,
        in host: NSWindow?,
        hostWasVisibleAtPresent: Bool
    ) {
        guard let host, let responder else { return }
        if hostWasVisibleAtPresent && !host.isVisible {
            return
        }
        guard host.attachedSheet == nil else { return }
        guard host.firstResponder !== responder else { return }
        if let view = responder as? NSView {
            guard view.window === host else { return }
            guard KeyViewLoopCoordinator.isEligible(view) else { return }
        }
        host.makeFirstResponder(responder)
    }
}
