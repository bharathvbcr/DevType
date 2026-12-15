import Foundation
import ExpanderEngine
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore

final class AppRuleWorkbenchTests: XCTestCase {

    private func makeEspansoFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeAppRulesWorkbench-\(UUID().uuidString)", isDirectory: true)
        let matchDir = root.appendingPathComponent("match", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: matchDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)

        try """
        matches:
          - trigger: ":base"
            replace: "ok"
        """.write(to: matchDir.appendingPathComponent("base.yml"), atomically: true, encoding: .utf8)

        try """
        matches:
          - trigger: ":wz"
            replace: "wez-ok"
        """.write(to: matchDir.appendingPathComponent("_wezterm.yml"), atomically: true, encoding: .utf8)

        try """
        filter_exec: wezterm
        extra_includes:
          - ../match/_wezterm.yml
        """.write(to: configDir.appendingPathComponent("wezterm.yml"), atomically: true, encoding: .utf8)

        try """
        filter_exec: Terminal
        enable: false
        """.write(to: configDir.appendingPathComponent("terminal.yml"), atomically: true, encoding: .utf8)

        return root
    }

    func testPreviewSheetShowsAppRulesTabAndAppliesImmutableRemediations() throws {
        let root = try makeEspansoFixture()
        defer { try? FileManager.default.removeItem(at: root) }

        let plan = try SnippetImporter.prepareImport(from: root)
        let wezProposal = try XCTUnwrap(plan.appRuleProposals.first(where: { $0.configName == "wezterm.yml" }))
        let termProposal = try XCTUnwrap(plan.appRuleProposals.first(where: { $0.configName == "terminal.yml" }))

        let previewSet = SnippetStore.previewImportAllModes(plan, against: [])
        let sheet = SnippetImportPreviewSheet(previewSet: previewSet, onConfirm: { _ in }, onCancel: nil)
        _ = sheet.view

        XCTAssertTrue(sheet.hasAppRuleProposals)
        sheet.selectTab(.appRules)
        XCTAssertEqual(sheet.activeTab, .appRules)
        XCTAssertEqual(sheet.numberOfRows(in: sheet.tableView), 2)

        // Bind unresolved `wezterm.yml` to a bundle ID.
        sheet.bindAppRule(wezProposal.id, bundleIDs: ["com.github.wez.wezterm"])
        let boundProposal = try XCTUnwrap(sheet.currentPlan.appRuleProposals.first(where: { $0.id == wezProposal.id }))
        XCTAssertEqual(boundProposal.status, .resolved)
        XCTAssertEqual(boundProposal.resolvedBundleIDs, ["com.github.wez.wezterm"])
        let boundGroup = try XCTUnwrap(sheet.currentPlan.groups.first(where: { $0.name == "_wezterm" }))
        XCTAssertEqual(boundGroup.includeApps, ["com.github.wez.wezterm"])
        XCTAssertEqual(boundGroup.includeExecPatterns, [])

        // Toggle global mute off on `terminal.yml`.
        XCTAssertEqual(sheet.currentPlan.approvedGlobalMuteBundleIDs, ["com.apple.Terminal"])
        sheet.toggleGlobalMuteForAppRule(termProposal.id)
        XCTAssertEqual(sheet.currentPlan.approvedGlobalMuteBundleIDs, [])

        // Skip `wezterm.yml` rule and confirm status transitions to `.skipped`.
        sheet.toggleSkipAppRule(wezProposal.id)
        let skippedProposal = try XCTUnwrap(sheet.currentPlan.appRuleProposals.first(where: { $0.id == wezProposal.id }))
        XCTAssertEqual(skippedProposal.status, .skipped)
    }

    func testPreviewSheetOmitsAppRulesTabWhenNoProposalsExist() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeNoAppRules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let yaml = """
        matches:
          - trigger: ";hi"
            replace: "Hello"
        """
        let source = dir.appendingPathComponent("General.yml")
        try yaml.write(to: source, atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: source)
        let previewSet = SnippetStore.previewImportAllModes(plan, against: [])

        let sheet = SnippetImportPreviewSheet(previewSet: previewSet, onConfirm: { _ in }, onCancel: nil)
        _ = sheet.view

        XCTAssertFalse(sheet.hasAppRuleProposals)
        sheet.selectTab(.appRules)
        XCTAssertEqual(sheet.activeTab, .importable)
    }

    func testApplyApprovedGlobalMutesOnlyCommitsApprovedBundleIDs() throws {
        let root = try makeEspansoFixture()
        defer { try? FileManager.default.removeItem(at: root) }

        // Add a second disable rule (`notes.yml`) that we opt out of global mute via remediation.
        try """
        filter_exec: Notes
        enable: false
        """.write(
            to: root.appendingPathComponent("config/notes.yml"),
            atomically: true,
            encoding: .utf8
        )

        let basePlan = try SnippetImporter.prepareImport(from: root)
        let notesProposal = try XCTUnwrap(basePlan.appRuleProposals.first(where: { $0.configName == "notes.yml" }))
        let remediatedPlan = basePlan.applyingRemediations(
            appRuleRemediations: [notesProposal.id: .init(applyGlobalMute: false)]
        )

        let muteDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeMuteCommit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: muteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: muteDir) }

        let muteStore = AppMuteStore(fileURL: muteDir.appendingPathComponent("muted-apps.json"))
        SnippetImportFlow.applyApprovedGlobalMutes(from: remediatedPlan, to: muteStore)

        XCTAssertTrue(muteStore.isMuted("com.apple.Terminal"))
        XCTAssertFalse(muteStore.isMuted("com.apple.Notes"))
    }

    func testSnippetImportFlowCommitsGlobalMutesOnlyAfterSuccessfulSave() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportFlow.swift")
        XCTAssertTrue(source.contains("let committed = store.commitImport(remediatedPlan, mode: mode)"))
        XCTAssertTrue(source.contains("if committed.summary.outcome.didSave {"))
        XCTAssertTrue(source.contains("Self.applyApprovedGlobalMutes(from: remediatedPlan, to: .shared)"))
    }
}
