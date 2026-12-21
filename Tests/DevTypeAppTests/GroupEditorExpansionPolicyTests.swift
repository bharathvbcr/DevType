import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// A stored group `ExpansionPolicy` overrides the legacy firing rule of every snippet that
/// inherits it (a punctuation-started trigger stops firing immediately under `.default`). The
/// editor shows `.default` for a group that has no policy, so saving it untouched must not write
/// that policy back: renaming or recoloring a group may not change how its snippets expand.
@MainActor
final class GroupEditorExpansionPolicyTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private struct Editor {
        let panel: NSPanel
        let views: [NSView]

        var saveButton: NSButton? {
            views.compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("saveTapped") }
        }

        func segmentedControl(labelled label: String) -> NSSegmentedControl? {
            views.compactMap { $0 as? NSSegmentedControl }
                .first { $0.accessibilityLabel() == label }
        }

        func editableField(labelled label: String) -> NSTextField? {
            views.compactMap { $0 as? NSTextField }
                .first { $0.isEditable && $0.accessibilityLabel() == label }
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func present(
        existing: SnippetGroup?,
        completion: @escaping (GroupDraft?) -> Void
    ) throws -> Editor {
        GroupEditorSheet.present(
            from: nil,
            existing: existing,
            validate: { _ in nil },
            completion: completion
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)) == "GroupEditorKeyablePanel"
            }
        )
        return Editor(panel: panel, views: descendants(of: try XCTUnwrap(panel.contentView)))
    }

    private func saveUntouched(_ existing: SnippetGroup?, name: String? = nil) throws -> GroupDraft {
        var saved: GroupDraft?
        let editor = try present(existing: existing) { saved = $0 }
        if let name {
            let field = try XCTUnwrap(editor.editableField(labelled: LocalizationManager.shared.s("ax.groupeditor.name")))
            field.stringValue = name
        }
        try XCTUnwrap(editor.saveButton).performClick(nil)
        return try XCTUnwrap(saved, "save must finish the editor")
    }

    func testEditingAGroupWithoutAPolicyKeepsItWithoutOne() throws {
        let group = SnippetGroup(name: "Work")
        XCTAssertNil(group.expansionPolicy)
        let draft = try saveUntouched(group)
        XCTAssertNil(draft.expansionPolicy, "an untouched editor must not write the displayed default")
    }

    func testCreatingAGroupWithoutTouchingThePolicyStoresNone() throws {
        let draft = try saveUntouched(nil, name: "Fresh")
        XCTAssertNil(draft.expansionPolicy)
    }

    func testEditingAGroupKeepsItsStoredPolicy() throws {
        var group = SnippetGroup(name: "Code")
        let stored = ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        group.expansionPolicy = stored
        let draft = try saveUntouched(group)
        XCTAssertEqual(draft.expansionPolicy, stored)
    }

    func testChangingTheModeStoresThePolicyTheUserChose() throws {
        var saved: GroupDraft?
        let editor = try present(existing: SnippetGroup(name: "Work")) { saved = $0 }
        let mode = try XCTUnwrap(
            editor.segmentedControl(labelled: LocalizationManager.shared.s("ax.groupeditor.expansionMode"))
        )
        mode.selectedSegment = 0
        _ = mode.sendAction(mode.action, to: mode.target)
        try XCTUnwrap(editor.saveButton).performClick(nil)
        let draft = try XCTUnwrap(saved)
        XCTAssertEqual(draft.expansionPolicy?.delimiterMode, .immediate)
    }

    func testEditingAGroupWithoutCaseModeKeepsItNil() throws {
        let group = SnippetGroup(name: "Legacy Case")
        XCTAssertNil(group.caseMode)
        let draft = try saveUntouched(group)
        XCTAssertNil(draft.caseMode, "an untouched editor must not write the displayed case mode default")
    }

    func testCreatingAGroupWithoutTouchingCaseModeStoresNil() throws {
        let draft = try saveUntouched(nil, name: "Fresh Case")
        XCTAssertNil(draft.caseMode)
    }

    func testEditingAGroupKeepsItsStoredCaseMode() throws {
        let group = SnippetGroup(name: "Prose", caseMode: .adaptToCase)
        let draft = try saveUntouched(group)
        XCTAssertEqual(draft.caseMode, .adaptToCase)
    }

    func testChangingCaseModeStoresTheChosenDefault() throws {
        var saved: GroupDraft?
        let editor = try present(existing: SnippetGroup(name: "Prose")) { saved = $0 }
        let control = try XCTUnwrap(
            editor.segmentedControl(labelled: LocalizationManager.shared.s("ax.groupeditor.caseMode"))
        )
        control.selectedSegment = 2
        _ = control.sendAction(control.action, to: control.target)
        try XCTUnwrap(editor.saveButton).performClick(nil)
        let draft = try XCTUnwrap(saved)
        XCTAssertEqual(draft.caseMode, .adaptToCase)
    }

    func testNewSnippetInGroupWithCaseModeInheritsGroupDefaultAndUpdatesOnGroupChange() {
        let adaptGroup = SnippetGroup(name: "Prose", caseMode: .adaptToCase)
        let ignoreGroup = SnippetGroup(name: "Casual", caseMode: .ignoreCase)
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [adaptGroup, ignoreGroup],
            currentGroupID: adaptGroup.id,
            loc: .shared,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        _ = controller.view

        XCTAssertNil(controller.selectedCaseModeOverride)
        XCTAssertEqual(controller.effectiveCaseModeForDraft(), .adaptToCase)
        XCTAssertFalse(controller.caseModeInheritedBadge.isHidden)

        // Switching groups updates the inherited case mode live.
        controller.groupPopup.selectItem(at: 1)
        _ = controller.groupPopup.sendAction(controller.groupPopup.action, to: controller.groupPopup.target)
        XCTAssertNil(controller.selectedCaseModeOverride)
        XCTAssertEqual(controller.effectiveCaseModeForDraft(), .ignoreCase)
        XCTAssertFalse(controller.caseModeInheritedBadge.isHidden)
    }
}
