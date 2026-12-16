import AppKit
import XCTest
@testable import DevTypeAppCore

/// Reusable AppKit accessibility tree auditor for DevType's voice management windows.
///
/// Walks a window's visible view hierarchy (including materialized table rows for visible
/// `NSTableView`s) and asserts that every visible `NSTableView`, editable `NSTextField`,
/// `NSProgressIndicator`, `AsyncProgressBarView`, `NSButton`, and exposed `NSImageView` carries a
/// non-empty accessibility label and expected role, and that custom `NSTableCellView` rows expose
/// row accessibility descriptors.
///
/// Decorative controls or icons may opt out only by explicitly setting
/// `setAccessibilityElement(false)`.
@MainActor
enum VoiceAccessibilityAudit {
    /// The Voice HUD's binary header toggles (pin, compact) present as AXCheckBox by design
    /// (VoiceOverlayAccessibilityCoordinator.configureHeaderToggle); every other NSButton
    /// must still be an AXButton.
    static let headerToggleIdentifiers: Set<String> = ["voice.hud.pin", "voice.hud.compact"]

    struct Violation: Equatable, CustomStringConvertible {
        let viewType: String
        let identifier: String?
        let reason: String

        var description: String {
            let idPart = identifier.map { " [\($0)]" } ?? ""
            return "\(viewType)\(idPart): \(reason)"
        }
    }

    static func audit(window: NSWindow) -> [Violation] {
        guard let contentView = window.contentView else {
            return [
                Violation(
                    viewType: String(describing: type(of: window)),
                    identifier: window.identifier?.rawValue,
                    reason: "window has no contentView to audit"
                )
            ]
        }
        contentView.layoutSubtreeIfNeeded()
        return audit(rootView: contentView)
    }

    static func audit(rootView: NSView) -> [Violation] {
        var violations: [Violation] = []
        var visited: Set<ObjectIdentifier> = []
        var queue: [NSView] = [rootView]

        while !queue.isEmpty {
            let view = queue.removeFirst()
            let key = ObjectIdentifier(view)
            guard !visited.contains(key) else { continue }
            visited.insert(key)

            guard !view.isHidden else { continue }

            auditSingleView(view, violations: &violations)

            if let tableView = view as? NSTableView {
                for cell in materializedCells(for: tableView) {
                    queue.append(cell)
                }
            }

            for subview in view.subviews {
                queue.append(subview)
            }
        }

        return violations
    }

    static func assertClean(
        window: NSWindow,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let violations = audit(window: window)
        XCTAssertTrue(
            violations.isEmpty,
            "VoiceAccessibilityAudit found \(violations.count) violation(s):\n"
                + violations.map(\.description).joined(separator: "\n"),
            file: file,
            line: line
        )
    }

    static func assertClean(
        rootView: NSView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let violations = audit(rootView: rootView)
        XCTAssertTrue(
            violations.isEmpty,
            "VoiceAccessibilityAudit found \(violations.count) violation(s):\n"
                + violations.map(\.description).joined(separator: "\n"),
            file: file,
            line: line
        )
    }

    // MARK: - Private Checks

    private static func auditSingleView(_ view: NSView, violations: inout [Violation]) {
        let typeName = String(describing: type(of: view))
        let id = view.identifier?.rawValue

        if let cell = view as? NSTableCellView {
            if !cell.isAccessibilityElement() {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "custom table cell is not exposed as an accessibility element (missing RowAccessibilityDescriptor)"
                    )
                )
            }
            if cell.accessibilityRole() != .row {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .row, got \(String(describing: cell.accessibilityRole()))"
                    )
                )
            }
            if trimmedNonEmpty(cell.accessibilityLabel()) == nil {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "custom table cell has empty accessibilityLabel"
                    )
                )
            }
            return
        }

        if let tableView = view as? NSTableView {
            if tableView.accessibilityRole() != .table {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .table, got \(String(describing: tableView.accessibilityRole()))"
                    )
                )
            }
            if trimmedNonEmpty(tableView.accessibilityLabel()) == nil {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "NSTableView has empty accessibilityLabel"
                    )
                )
            }
            return
        }

        if let textField = view as? NSTextField, textField.isEditable {
            guard isEffectiveElement(textField) else { return }
            if effectiveRole(textField) != .textField {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .textField, got \(String(describing: effectiveRole(textField)))"
                    )
                )
            }
            if trimmedNonEmpty(effectiveLabel(textField)) == nil {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "editable NSTextField has empty accessibilityLabel"
                    )
                )
            }
            return
        }

        if let indicator = view as? NSProgressIndicator {
            guard isEffectiveElement(indicator) else { return }
            if effectiveRole(indicator) != .progressIndicator {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .progressIndicator, got \(String(describing: effectiveRole(indicator)))"
                    )
                )
            }
            if trimmedNonEmpty(effectiveLabel(indicator)) == nil {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "NSProgressIndicator has empty accessibilityLabel"
                    )
                )
            }
            return
        }

        if let progressBar = view as? AsyncProgressBarView {
            guard isEffectiveElement(progressBar) else { return }
            if effectiveRole(progressBar) != .progressIndicator {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .progressIndicator, got \(String(describing: effectiveRole(progressBar)))"
                    )
                )
            }
            if trimmedNonEmpty(effectiveLabel(progressBar)) == nil {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "AsyncProgressBarView has empty accessibilityLabel"
                    )
                )
            }
            return
        }

        if let button = view as? NSButton {
            guard isEffectiveElement(button) else { return }
            let role = effectiveRole(button)
            let isValidRole: Bool
            if button is NSPopUpButton {
                isValidRole = role == .popUpButton
            } else if let identifier = button.identifier?.rawValue,
                      headerToggleIdentifiers.contains(identifier) {
                isValidRole = role == .checkBox
            } else {
                isValidRole = role == .button
            }
            if !isValidRole {
                let expectedDescription: String
                if button is NSPopUpButton {
                    expectedDescription = NSAccessibility.Role.popUpButton.rawValue
                } else if let identifier = button.identifier?.rawValue,
                          headerToggleIdentifiers.contains(identifier) {
                    expectedDescription = NSAccessibility.Role.checkBox.rawValue
                } else {
                    expectedDescription = NSAccessibility.Role.button.rawValue
                }
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role \(expectedDescription), got \(String(describing: role))"
                    )
                )
            }
            let resolvedLabel: String?
            if let explicit = effectiveLabel(button) {
                resolvedLabel = trimmedNonEmpty(explicit)
            } else if !(button is NSPopUpButton) {
                resolvedLabel = trimmedNonEmpty(effectiveTitle(button))
            } else {
                resolvedLabel = nil
            }
            if resolvedLabel == nil {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "NSButton has empty accessibilityLabel"
                    )
                )
            }
            return
        }

        if let imageView = view as? NSImageView {
            guard isEffectiveElement(imageView) else { return }
            if effectiveRole(imageView) != .image {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .image, got \(String(describing: effectiveRole(imageView)))"
                    )
                )
            }
            let resolvedLabel = trimmedNonEmpty(effectiveLabel(imageView))
                ?? trimmedNonEmpty(imageView.image?.accessibilityDescription)
            if resolvedLabel == nil {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "exposed NSImageView has empty accessibilityLabel (set label or opt out with setAccessibilityElement(false))"
                    )
                )
            }
        }
    }

    // MARK: - Effective accessibility semantics

    // An NSControl is a proxy for its cell in the accessibility hierarchy: on current AppKit the
    // control's own NSAccessibility getters can report defaults (AXUnknown, not an element) while
    // the cell carries the real role and label. Resolve the way the hierarchy does: the control's
    // explicit value first, then its cell's.

    /// Exposed unless the object carrying the semantics opts out: a control counts as hidden only
    /// when neither it nor its cell is an accessibility element.
    private static func isEffectiveElement(_ view: NSView) -> Bool {
        if view.isAccessibilityElement() { return true }
        if let cell = (view as? NSControl)?.cell { return cell.isAccessibilityElement() }
        return false
    }

    private static func effectiveRole(_ view: NSView) -> NSAccessibility.Role? {
        let own = view.accessibilityRole()
        if let own, own != .unknown { return own }
        if let cellRole = (view as? NSControl)?.cell?.accessibilityRole(), cellRole != .unknown {
            return cellRole
        }
        return own
    }

    private static func effectiveLabel(_ view: NSView) -> String? {
        view.accessibilityLabel() ?? (view as? NSControl)?.cell?.accessibilityLabel()
    }

    private static func effectiveTitle(_ view: NSView) -> String? {
        view.accessibilityTitle() ?? (view as? NSControl)?.cell?.accessibilityTitle()
    }

    private static func materializedCells(for tableView: NSTableView) -> [NSView] {
        guard tableView.numberOfRows > 0, tableView.numberOfColumns > 0 else {
            return []
        }
        var cells: [NSView] = []
        let firstColumn = tableView.tableColumns.first
        for row in 0..<tableView.numberOfRows {
            if let view = tableView.view(atColumn: 0, row: row, makeIfNecessary: true) {
                cells.append(view)
            } else if let view = tableView.delegate?.tableView?(
                tableView,
                viewFor: firstColumn,
                row: row
            ) {
                cells.append(view)
            }
        }
        return cells
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
