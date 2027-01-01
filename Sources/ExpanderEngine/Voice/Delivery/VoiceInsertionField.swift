import AppKit
import ApplicationServices

/// Which text field a finished dictation went into.
///
/// Text and process alone do not name a document: another window of the same app can hold the
/// same words. The element does, but only as evidence *against* a field. Hosts that rebuild
/// their accessibility tree hand out a new element for the same field, so a mismatch counts
/// only while the recorded element still answers.
public enum VoiceInsertionField {
    /// The accessibility reads, injected so the rule is testable without a window server.
    struct Access {
        var focused: () -> AXUIElement?
        /// `nil` when the element no longer answers.
        var role: (AXUIElement) -> String?
        var processIdentifier: (AXUIElement) -> pid_t?
        var ancestors: (AXUIElement) -> [AXUIElement]

        static let live = Access(
            focused: { AXContextChecker.shared.queryFocusedElement(allowTimeoutRetry: false).element },
            role: { AXContextChecker.shared.focusedElementRole(element: $0) },
            processIdentifier: { element in
                var pid: pid_t = 0
                guard AXUIElementGetPid(element, &pid) == .success else { return nil }
                return pid
            },
            ancestors: { SelectionReader.ancestors(of: $0) }
        )
    }

    /// The field to remember for an insertion into `processIdentifier`.
    ///
    /// Read twice: a host that answers with a new element each time would make every later
    /// comparison look like a different field, so nothing is remembered for it.
    static func forInsertion(in processIdentifier: pid_t, access: Access = .live) -> AXElementHandle? {
        guard let field = focused(in: processIdentifier, access: access),
              focused(in: processIdentifier, access: access) == field else { return nil }
        return field
    }

    /// The focused field of `processIdentifier`, or `nil` when focus is elsewhere, unreadable, or
    /// on a window-level container, which names no field.
    static func focused(in processIdentifier: pid_t, access: Access) -> AXElementHandle? {
        guard processIdentifier > 0,
              let element = access.focused(),
              access.processIdentifier(element) == processIdentifier,
              isField(element, access: access) else { return nil }
        return AXElementHandle(element)
    }

    /// Whether focus is provably in a different field than `recorded`.
    ///
    /// Anything unreadable, and an element inside the other (a host may answer with the web area
    /// on one read and the field within it on the next), is not proof.
    public static func wasLeft(_ recorded: AXElementHandle) -> Bool {
        wasLeft(recorded.element, access: .live)
    }

    static func wasLeft(_ recorded: AXUIElement, access: Access) -> Bool {
        guard let processIdentifier = access.processIdentifier(recorded),
              let current = focused(in: processIdentifier, access: access)?.element,
              !CFEqual(current, recorded),
              isField(recorded, access: access) else { return false }
        return !access.ancestors(current).contains { CFEqual($0, recorded) }
            && !access.ancestors(recorded).contains { CFEqual($0, current) }
    }

    private static func isField(_ element: AXUIElement, access: Access) -> Bool {
        guard let role = access.role(element) else { return false }
        return !AXContextChecker.isWindowLevelContainer(role: role)
    }
}
