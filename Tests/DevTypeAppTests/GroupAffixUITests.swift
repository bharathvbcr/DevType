import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class GroupAffixUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    func testGroupEditorSheetShowsInheritedAffixesAndSavesPrefixSuffix() throws {
        var saved: GroupDraft?
        let existing = SnippetGroup(name: "SQL", triggerPrefix: "sql.", triggerSuffix: ";")
        GroupEditorSheet.present(
            from: nil,
            existing: existing,
            inheritedAffixes: (prefix: ":w.", suffix: ""),
            validate: { _ in nil },
            completion: { saved = $0 }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)) == "GroupEditorKeyablePanel"
            }
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let previewLabel = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == "groupeditor.inheritedAffixesLabel"
            }
        )
        XCTAssertFalse(previewLabel.isHidden)
        XCTAssertTrue(previewLabel.stringValue.contains(":w."))
        XCTAssertTrue(previewLabel.stringValue.contains(":w.sql.<trigger>;"))

        let prefixField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == "groupeditor.triggerPrefixField"
            }
        )
        prefixField.stringValue = "db."

        let saveButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("saveTapped")
            }
        )
        saveButton.performClick(nil)

        let draft = try XCTUnwrap(saved)
        XCTAssertEqual(draft.triggerPrefix, "db.")
        XCTAssertEqual(draft.triggerSuffix, ";")
    }

    func testConflictResolverSnapshotAndInlineRenameRespectGroupAffixes() {
        let sel = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT ")
        let dupe = SnippetModel(title: "Direct", triggerKeyword: ":w.sql.sel", replacementText: "OTHER")
        let work = SnippetGroup(name: "Work", triggerPrefix: ":w.")
        let sql = SnippetGroup(name: "SQL", snippets: [sel], parentID: work.id, triggerPrefix: "sql.")
        let other = SnippetGroup(name: "Other", snippets: [dupe])

        let snapshot = ConflictResolverSnapshot(groups: [work, sql, other], detectionEnabled: true)
        XCTAssertEqual(snapshot.conflictCount, 1)
        XCTAssertEqual(snapshot.rows[0].items.map(\.effectiveTrigger), [":w.sql.sel", ":w.sql.sel"])

        let tooLong = ConflictInlineRenameValidator.validate(
            rawTrigger: String(repeating: "a", count: 60),
            for: sel,
            in: [work, sql, other],
            detectionEnabled: true
        )
        XCTAssertEqual(tooLong, .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit))
    }

    func testSnippetTriggerAuthoringValidatorRespectsIgnoreGroupAffixes() {
        // Opted out of the group prefix, so its literal ":w.sel" is what the matcher sees; a
        // snippet in a ":w." group without the opt-out would compose to ":w.:w.sel".
        let existing = SnippetModel(
            title: "Direct",
            triggerKeyword: ":w.sel",
            replacementText: "A",
            ignoreGroupAffixes: true
        )
        let work = SnippetGroup(name: "Work", snippets: [existing], triggerPrefix: ":w.")

        let withAffixes = SnippetTriggerAuthoringValidator.conflict(
            trigger: "sel",
            caseSensitive: false,
            requireWordBoundary: true,
            groupID: work.id,
            excludingID: nil,
            groups: [work],
            detectionEnabled: true,
            ignoreGroupAffixes: false
        )
        XCTAssertEqual(withAffixes?.kind, .duplicateTrigger)

        let ignoringAffixes = SnippetTriggerAuthoringValidator.conflict(
            trigger: "sel",
            caseSensitive: false,
            requireWordBoundary: true,
            groupID: work.id,
            excludingID: nil,
            groups: [work],
            detectionEnabled: true,
            ignoreGroupAffixes: true
        )
        XCTAssertNil(ignoringAffixes)
    }

    func testLibraryExporterLossyNoticeFlagsGroupAffixesAndOptOut() {
        let withPrefix = [SnippetGroup(name: "Work", triggerPrefix: ":w.")]
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .espansoYAML, groups: withPrefix))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .csv, groups: withPrefix))
        XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .devTypeArchive, groups: withPrefix))

        let withOptOut = [
            SnippetGroup(
                name: "General",
                snippets: [
                    SnippetModel(
                        title: "Sig",
                        triggerKeyword: "sig",
                        replacementText: "Best",
                        ignoreGroupAffixes: true
                    )
                ]
            )
        ]
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .espansoYAML, groups: withOptOut))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .espansoDirectory, groups: withOptOut))
    }
}
