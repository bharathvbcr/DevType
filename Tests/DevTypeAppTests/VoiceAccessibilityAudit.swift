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
            guard textField.isAccessibilityElement() else { return }
            if textField.accessibilityRole() != .textField {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .textField, got \(String(describing: textField.accessibilityRole()))"
                    )
                )
            }
            if trimmedNonEmpty(textField.accessibilityLabel()) == nil {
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
            guard indicator.isAccessibilityElement() else { return }
            if indicator.accessibilityRole() != .progressIndicator {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .progressIndicator, got \(String(describing: indicator.accessibilityRole()))"
                    )
                )
            }
            if trimmedNonEmpty(indicator.accessibilityLabel()) == nil {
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
            guard progressBar.isAccessibilityElement() else { return }
            if progressBar.accessibilityRole() != .progressIndicator {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .progressIndicator, got \(String(describing: progressBar.accessibilityRole()))"
                    )
                )
            }
            if trimmedNonEmpty(progressBar.accessibilityLabel()) == nil {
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
            guard button.isAccessibilityElement() else { return }
            let expectedRole: NSAccessibility.Role = button is NSPopUpButton ? .popUpButton : .button
            if button.accessibilityRole() != expectedRole {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role \(expectedRole.rawValue), got \(String(describing: button.accessibilityRole()))"
                    )
                )
            }
            let resolvedLabel: String?
            if let explicit = button.accessibilityLabel() {
                resolvedLabel = trimmedNonEmpty(explicit)
            } else if !(button is NSPopUpButton) {
                resolvedLabel = trimmedNonEmpty(button.accessibilityTitle())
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
            guard imageView.isAccessibilityElement() else { return }
            if imageView.accessibilityRole() != .image {
                violations.append(
                    Violation(
                        viewType: typeName,
                        identifier: id,
                        reason: "expected role .image, got \(String(describing: imageView.accessibilityRole()))"
                    )
                )
            }
            let resolvedLabel = trimmedNonEmpty(imageView.accessibilityLabel())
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
