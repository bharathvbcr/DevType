import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

final class EditorKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }

    /// Wired by the controller so ⌘Return saves even while the multi-line
    /// replacement editor holds focus.
    var saveHandler: (() -> Void)? {
        get { submitHandler }
        set { submitHandler = newValue }
    }
}
