import AppKit

extension NSStackView {
    /// Makes arranged views span a vertical stack from its leading to its trailing edge.
    ///
    /// `alignment = .width` reads as if it did this and does not: it adds no constraint between
    /// the views and the stack's own width, so wrapping labels kept whatever width they first laid
    /// out at and hung off the trailing edge of the card.
    ///
    /// - Parameter exceptions: views that keep their natural width at the leading edge.
    func fillWidth(except exceptions: [NSView] = []) {
        alignment = .leading
        for view in arrangedSubviews where !exceptions.contains(view) {
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
    }
}
