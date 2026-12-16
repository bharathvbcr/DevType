import AppKit

/// Reusable `NSTableCellView` base class for table rows that contain text labels alongside
/// interactive action buttons.
///
/// Collapses child labels and buttons out of the VoiceOver hierarchy so the row speaks as a
/// single coherent utterance, while exposing interactive row actions through standard
/// `accessibilityCustomActions` (VoiceOver Actions rotor).
class AccessibleActionRowView: NSTableCellView {
    struct RowAction {
        let title: String
        let handler: () -> Bool

        init(title: String, handler: @escaping () -> Bool) {
            self.title = title
            self.handler = handler
        }

        init(title: String, action: @escaping () -> Void) {
            self.title = title
            self.handler = {
                action()
                return true
            }
        }
    }

    private var rowCustomActions: [NSAccessibilityCustomAction] = []

    /// Configures the row as a single accessible element with the supplied summary label,
    /// optional value/help text, and VoiceOver custom actions.
    func configureAccessibility(
        label: String,
        value: String? = nil,
        help: String? = nil,
        actions: [RowAction] = []
    ) {
        // The shared row descriptor owns the collapse-and-label step; this view only adds actions
        // via VoiceOver's Actions rotor, so collapsing child action buttons is intentional.
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: label,
                value: value,
                help: help,
                allowsHiddenInteractiveControls: true
            )
        )

        rowCustomActions = actions
            .filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { action in
                NSAccessibilityCustomAction(name: action.title) {
                    action.handler()
                }
            }
        setAccessibilityCustomActions(rowCustomActions.isEmpty ? nil : rowCustomActions)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        rowCustomActions.isEmpty ? nil : rowCustomActions
    }
}
