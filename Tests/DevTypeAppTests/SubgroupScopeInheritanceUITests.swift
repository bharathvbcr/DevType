import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SubgroupScopeInheritanceUITests: XCTestCase {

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

        var scopeInheritanceSection: NSView? {
            views.first { $0.identifier?.rawValue == "groupeditor.scopeInheritanceSection" }
        }

        var scopeInheritanceControl: NSSegmentedControl? {
            views.compactMap { $0 as? NSSegmentedControl }
                .first { $0.identifier?.rawValue == "groupeditor.scopeInheritanceControl" }
        }

        var effectiveScopePreviewLabel: NSTextField? {
            views.compactMap { $0 as? NSTextField }
                .first { $0.identifier?.rawValue == "groupeditor.effectiveScopePreviewLabel" }
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func present(
        existing: SnippetGroup?,
        parentOptions: [GroupParentOption] = [],
        initialParentID: UUID? = nil,
        completion: @escaping (GroupDraft?) -> Void
    ) throws -> Editor {
        GroupEditorSheet.present(
            from: nil,
            existing: existing,
            parentOptions: parentOptions,
            initialParentID: initialParentID,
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

    // MARK: - SearchExpansionDeliveryGuard with Subgroup Inheritance & Overrides

    func testDeliveryGuardRespectsInheritedParentScopeOverrideAndDisabledAncestor() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-subgroup-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let muteStore = AppMuteStore(fileURL: tempDir.appendingPathComponent("muted-apps.json"))

        let snippet = SnippetModel(title: "Run", triggerKeyword: ";run", replacementText: "swift test")
        let safariRoot = SnippetGroup(name: "SafariRoot", includeApps: ["com.apple.Safari"])
        let inheritedChild = SnippetGroup(
            name: "InheritedChild",
            snippets: [snippet],
            parentID: safariRoot.id
        )
        let terminalContext = ScopeMatchContext(bundleID: "com.apple.Terminal")
        let safariContext = ScopeMatchContext(bundleID: "com.apple.Safari")

        // Inheriting SafariRoot refuses Terminal and allows Safari.
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: inheritedChild,
                groups: [safariRoot, inheritedChild],
                scopeContext: terminalContext,
                muteStore: muteStore
            ),
            .refuseOutOfScope(bundleID: "com.apple.Terminal")
        )
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: inheritedChild,
                groups: [safariRoot, inheritedChild],
                scopeContext: safariContext,
                muteStore: muteStore
            ),
            .allow
        )

        // Switching to overrideParentScope with Terminal allows Terminal and refuses Safari.
        let overrideChild = SnippetGroup(
            name: "OverrideChild",
            includeApps: ["com.apple.Terminal"],
            snippets: [snippet],
            parentID: safariRoot.id,
            scopeInheritanceMode: .overrideParentScope
        )
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: overrideChild,
                groups: [safariRoot, overrideChild],
                scopeContext: terminalContext,
                muteStore: muteStore
            ),
            .allow
        )
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: overrideChild,
                groups: [safariRoot, overrideChild],
                scopeContext: safariContext,
                muteStore: muteStore
            ),
            .refuseOutOfScope(bundleID: "com.apple.Safari")
        )

        // Disabling SafariRoot refuses delivery even when OverrideChild overrides scope.
        var disabledRoot = safariRoot
        disabledRoot.enabled = false
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: overrideChild,
                groups: [disabledRoot, overrideChild],
                scopeContext: terminalContext,
                muteStore: muteStore
            ),
            .refuseOutOfScope(bundleID: "com.apple.Terminal")
        )
    }

    // MARK: - GroupEditorSheet Visibility, Preview & Persistence

    func testRootGroupHidesScopeInheritanceControl() throws {
        var saved: GroupDraft?
        let root = SnippetGroup(name: "Root")
        let editor = try present(existing: root, parentOptions: []) { saved = $0 }

        XCTAssertEqual(editor.scopeInheritanceSection?.isHidden, true)
        try XCTUnwrap(editor.saveButton).performClick(nil)
        XCTAssertEqual(saved?.scopeInheritanceMode, .inheritAndRestrict)
    }

    func testSubgroupShowsScopeInheritanceControlUpdatesPreviewAndPersistsOverride() throws {
        var saved: GroupDraft?
        let parent = SnippetGroup(name: "Work", includeApps: ["com.apple.Safari"])
        let child = SnippetGroup(
            name: "Terminal",
            includeApps: ["com.apple.Terminal"],
            parentID: parent.id,
            scopeInheritanceMode: .inheritAndRestrict
        )
        let option = GroupParentOption(
            id: parent.id,
            title: "Work",
            inheritedAffixes: (prefix: "", suffix: ""),
            inheritedScopeGroups: [parent],
            ancestorChainDisabled: false
        )

        let editor = try present(
            existing: child,
            parentOptions: [option],
            initialParentID: parent.id
        ) { saved = $0 }

        XCTAssertEqual(editor.scopeInheritanceSection?.isHidden, false)
        let control = try XCTUnwrap(editor.scopeInheritanceControl)
        XCTAssertEqual(control.segmentCount, 2)
        XCTAssertEqual(control.selectedSegment, 0)

        let preview = try XCTUnwrap(editor.effectiveScopePreviewLabel)
        XCTAssertFalse(preview.stringValue.isEmpty)
        let inheritedText = preview.stringValue

        // Switch to Override Parent Scope and verify live preview updates.
        control.selectedSegment = 1
        _ = control.sendAction(control.action, to: control.target)
        XCTAssertNotEqual(preview.stringValue, inheritedText)

        try XCTUnwrap(editor.saveButton).performClick(nil)
        XCTAssertEqual(saved?.scopeInheritanceMode, .overrideParentScope)
    }

    func testEffectiveScopePreviewTextReflectsConflictOverrideAndDisabledAncestor() {
        let loc = LocalizationManager.shared
        let parent = SnippetGroup(name: "Work", includeApps: ["com.apple.Safari"])
        let disjointOwn = SnippetAppScope(includeApps: ["com.apple.Terminal"], excludeApps: [])

        let conflictPreview = GroupEditorController.effectiveScopePreviewText(
            mode: .inheritAndRestrict,
            ownScope: disjointOwn,
            inheritedScopeGroups: [parent],
            ancestorChainDisabled: false,
            loc: loc
        )
        XCTAssertTrue(
            conflictPreview.contains(loc.s("groupeditor.scopeInheritance.preview.conflict"))
        )

        let overrideEnabledPreview = GroupEditorController.effectiveScopePreviewText(
            mode: .overrideParentScope,
            ownScope: disjointOwn,
            inheritedScopeGroups: [parent],
            ancestorChainDisabled: false,
            loc: loc
        )
        let overrideDisabledPreview = GroupEditorController.effectiveScopePreviewText(
            mode: .overrideParentScope,
            ownScope: disjointOwn,
            inheritedScopeGroups: [parent],
            ancestorChainDisabled: true,
            loc: loc
        )
        XCTAssertFalse(
            overrideDisabledPreview.contains(loc.s("groupeditor.scopeInheritance.preview.conflict"))
        )
        XCTAssertEqual(
            overrideDisabledPreview,
            loc.s("groupeditor.scopeInheritance.preview.ancestorDisabled", overrideEnabledPreview)
        )
    }

    // MARK: - Lossy Export Notice & Localization Parity

    func testLossyFormatNoticeFlagsOverrideParentScopeForExternalFormats() {
        let root = SnippetGroup(name: "Work")
        let child = SnippetGroup(
            name: "Override",
            parentID: root.id,
            scopeInheritanceMode: .overrideParentScope
        )
        XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .devTypeJSON, groups: [root, child]))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .csv, groups: [root, child]))
    }

    func testAllScopeInheritanceLocalizationKeysExistAcrossConcreteLanguages() {
        let keys = [
            "groupeditor.scopeInheritance",
            "groupeditor.scopeInheritance.inherit",
            "groupeditor.scopeInheritance.override",
            "ax.groupeditor.scopeInheritance",
            "groupeditor.scopeInheritance.preview.inherit",
            "groupeditor.scopeInheritance.preview.override",
            "groupeditor.scopeInheritance.preview.conflict",
            "groupeditor.scopeInheritance.preview.ancestorDisabled",
            "manager.group.overrideScope.tooltip"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing localization for \(key) in \(language.rawValue)")
            }
        }
    }
}
