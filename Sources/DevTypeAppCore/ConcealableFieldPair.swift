import AppKit

/// Owns a paired `NSSecureTextField` (concealed) and `NSTextField` (revealed) representing one
/// logical secret input field.
///
/// Guarantees that exactly one twin is attached to its container at any moment, shares one
/// accessibility label/caption across both twins, clears both twins on demand, and preserves
/// focus and caret position on swap without hijacking focus from unrelated controls.
///
/// Secret isolation: this helper never logs, retains after `clear()`, or passes field contents
/// into accessibility announcements.
final class ConcealableFieldPair {
    let concealedField: NSSecureTextField
    let revealedField: NSTextField

    private(set) var isRevealed = false
    private weak var container: NSStackView?
    private var insertionIndex = 0

    init(
        concealedField: NSSecureTextField = ThemedSecureTextField(),
        revealedField: NSTextField = ThemedTextField()
    ) {
        self.concealedField = concealedField
        self.revealedField = revealedField
    }

    /// The twin currently installed in the view hierarchy.
    var activeField: NSTextField {
        isRevealed ? revealedField : concealedField
    }

    /// The twin currently detached from the view hierarchy.
    var inactiveField: NSTextField {
        isRevealed ? concealedField : revealedField
    }

    /// Reads or writes the text on the currently active twin.
    var stringValue: String {
        get { activeField.stringValue }
        set { activeField.stringValue = newValue }
    }

    /// Applies enabled state across both twins so swapping never resurrects a stale enabled flag.
    var isEnabled: Bool {
        get { activeField.isEnabled }
        set {
            concealedField.isEnabled = newValue
            revealedField.isEnabled = newValue
        }
    }

    /// Configures shared placeholder, delegate, and optional identifiers on both twins.
    func configure(
        placeholder: String?,
        delegate: NSTextFieldDelegate?,
        concealedIdentifier: NSUserInterfaceItemIdentifier? = nil,
        revealedIdentifier: NSUserInterfaceItemIdentifier? = nil
    ) {
        concealedField.placeholderString = placeholder
        revealedField.placeholderString = placeholder
        concealedField.delegate = delegate
        revealedField.delegate = delegate
        if let concealedIdentifier {
            concealedField.identifier = concealedIdentifier
        }
        if let revealedIdentifier {
            revealedField.identifier = revealedIdentifier
        }
    }

    /// Binds both twins to the same VoiceOver label and caption element so the pair reads as a
    /// single field regardless of reveal state.
    func bindAccessibility(label: String, titleUIElement: Any?) {
        concealedField.setAccessibilityLabel(label)
        concealedField.setAccessibilityTitleUIElement(titleUIElement)
        revealedField.setAccessibilityLabel(label)
        revealedField.setAccessibilityTitleUIElement(titleUIElement)
    }

    /// Installs only the active twin into `stackView` at `index`, detaching the inactive twin.
    func install(in stackView: NSStackView, at index: Int = 0) {
        container = stackView
        insertionIndex = max(0, index)
        detach(inactiveField, from: stackView)
        if activeField.superview !== stackView {
            let clamped = min(insertionIndex, stackView.arrangedSubviews.count)
            stackView.insertArrangedSubview(activeField, at: clamped)
        }
    }

    /// Swaps between the concealed and revealed twins when `revealed != isRevealed`.
    ///
    /// Focus ownership is inspected *before* removing the outgoing twin so that first responder
    /// and caret selection transfer to the incoming twin only when the outgoing twin (or its
    /// active field editor) owned focus in `window`.
    @discardableResult
    func setRevealed(_ revealed: Bool, window: NSWindow? = nil) -> Bool {
        guard revealed != isRevealed else { return false }

        let outgoing = activeField
        let targetWindow = window ?? outgoing.window
        let ownedFocus = Self.ownsFirstResponder(outgoing, in: targetWindow)
        let previousSelection = outgoing.currentEditor()?.selectedRange
        let carried = outgoing.stringValue

        isRevealed = revealed
        let incoming = activeField
        incoming.stringValue = carried
        Self.clearField(outgoing)

        if let container {
            let existingIndex = container.arrangedSubviews.firstIndex(where: { $0 === outgoing })
            let targetIndex = existingIndex ?? min(insertionIndex, container.arrangedSubviews.count)
            detach(outgoing, from: container)
            let clamped = min(targetIndex, container.arrangedSubviews.count)
            container.insertArrangedSubview(incoming, at: clamped)
        } else {
            outgoing.removeFromSuperview()
            outgoing.nextKeyView = nil
        }

        if ownedFocus, incoming.isEnabled, let targetWindow {
            targetWindow.makeFirstResponder(incoming)
            if let editor = incoming.currentEditor() {
                let utf16Length = carried.utf16.count
                let targetLocation = min(previousSelection?.location ?? utf16Length, utf16Length)
                let maxLength = max(0, utf16Length - targetLocation)
                let targetLength = min(previousSelection?.length ?? 0, maxLength)
                editor.selectedRange = NSRange(location: targetLocation, length: targetLength)
            }
        }

        return true
    }

    /// Clears both twins and any active field editors so no secret material remains in either view.
    func clear() {
        Self.clearField(concealedField)
        Self.clearField(revealedField)
    }

    private func detach(_ field: NSTextField, from stackView: NSStackView) {
        if stackView.arrangedSubviews.contains(where: { $0 === field }) {
            stackView.removeArrangedSubview(field)
        }
        if field.superview != nil {
            field.removeFromSuperview()
        }
        field.nextKeyView = nil
    }

    private static func clearField(_ field: NSTextField) {
        if let editor = field.currentEditor() as? NSTextView {
            editor.string = ""
        }
        field.stringValue = ""
    }

    private static func ownsFirstResponder(_ field: NSTextField, in window: NSWindow?) -> Bool {
        guard let window, let responder = window.firstResponder else { return false }
        if responder === field { return true }
        if let editor = field.currentEditor(), responder === editor { return true }
        if let textView = responder as? NSTextView, (textView.delegate as AnyObject?) === field {
            return true
        }
        if let responderView = responder as? NSView, responderView.isDescendant(of: field) {
            return true
        }
        return false
    }
}
