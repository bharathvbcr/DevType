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

    /// Integration of #333 and #345: approved global mutes are part of `commitPlan`, the single
    /// post-commit step that also applies the package sidecars, rather than a second call site.
    func testSnippetImportFlowCommitsGlobalMutesOnlyAfterSuccessfulSave() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportFlow.swift")
        XCTAssertTrue(source.contains("let committed = store.commitImport(remediatedPlan, mode: mode)"))
        XCTAssertTrue(source.contains("guard committed.summary.outcome.didSave else {"))
        XCTAssertTrue(source.contains("applyApprovedGlobalMutes(from: remediatedPlan, to: muteStore)"))
        XCTAssertFalse(source.contains("Self.applyApprovedGlobalMutes(from: remediatedPlan, to: .shared)"))

        let root = try makeEspansoFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try SnippetImporter.prepareImport(from: root)
        XCTAssertTrue(plan.approvedGlobalMuteBundleIDs.contains("com.apple.Terminal"))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeMuteCommitPlan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "devtype.apprules.commit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // A refused save mutes nothing.
        let corruptSnippets = directory.appendingPathComponent("snippets.json")
        try Data("{not-json".utf8).write(to: corruptSnippets)
        let failMuteStore = AppMuteStore(fileURL: directory.appendingPathComponent("fail-muted-apps.json"))
        let failed = SnippetImportFlow.commitPlan(
            plan,
            mode: .merge,
            store: SnippetStore(
                location: .init(fileURL: corruptSnippets, expectsExistingLibrary: true),
                deviceDefaults: defaults,
                localSupportDirectory: directory,
                watcherFactory: { _ in nil }
            ),
            muteStore: failMuteStore,
            preferencesStore: SyncedPreferencesStore(defaults: defaults, localDirectory: directory),
            injectionPolicyStore: AppInjectionPolicyStore(
                fileURL: directory.appendingPathComponent("fail-injection-policies.json")
            )
        )
        XCTAssertFalse(failed.summary.outcome.didSave)
        XCTAssertFalse(failMuteStore.isMuted("com.apple.Terminal"))

        // A successful save applies the approved mute through the same step.
        let goodDir = directory.appendingPathComponent("good", isDirectory: true)
        try FileManager.default.createDirectory(at: goodDir, withIntermediateDirectories: true)
        let muteStore = AppMuteStore(fileURL: goodDir.appendingPathComponent("muted-apps.json"))
        let committed = SnippetImportFlow.commitPlan(
            plan,
            mode: .merge,
            store: SnippetStore(
                location: .init(fileURL: goodDir.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
                deviceDefaults: defaults,
                localSupportDirectory: goodDir,
                watcherFactory: { _ in nil }
            ),
            muteStore: muteStore,
            preferencesStore: SyncedPreferencesStore(defaults: defaults, localDirectory: goodDir),
            injectionPolicyStore: AppInjectionPolicyStore(
                fileURL: goodDir.appendingPathComponent("injection-policies.json")
            )
        )
        XCTAssertTrue(committed.summary.outcome.didSave)
        XCTAssertTrue(muteStore.isMuted("com.apple.Terminal"))
    }
}
