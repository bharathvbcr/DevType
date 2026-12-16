import Foundation
import XCTest
@testable import ExpanderEngine

final class RegexScopeAndEspansoAppRulesTests: XCTestCase {

    // MARK: - Backward-Compatible Codable

    func testLegacyJSONWithoutRegexOrExecScopeDecodesWithEmptyDefaults() throws {
        let legacySnippetJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "title": "Legacy",
          "triggerKeyword": ";leg",
          "replacementText": "hello",
          "includeApps": ["com.apple.Safari"]
        }
        """
        let snippet = try JSONDecoder().decode(SnippetModel.self, from: Data(legacySnippetJSON.utf8))
        XCTAssertEqual(snippet.includeWindowTitleRegexes, [])
        XCTAssertEqual(snippet.excludeWindowTitleRegexes, [])
        XCTAssertEqual(snippet.includeExecPatterns, [])
        XCTAssertEqual(snippet.excludeExecPatterns, [])

        let legacyGroupJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "Legacy Group",
          "snippets": []
        }
        """
        let group = try JSONDecoder().decode(SnippetGroup.self, from: Data(legacyGroupJSON.utf8))
        XCTAssertEqual(group.includeWindowTitleRegexes, [])
        XCTAssertEqual(group.excludeWindowTitleRegexes, [])
        XCTAssertEqual(group.includeExecPatterns, [])
        XCTAssertEqual(group.excludeExecPatterns, [])
    }

    func testRegexAndExecScopeFieldsRoundTripThroughJSON() throws {
        let snippet = SnippetModel(
            title: "Scoped",
            triggerKeyword: ";sc",
            replacementText: "ok",
            includeWindowTitleRegexes: ["GitHub|Pull Request"],
            excludeWindowTitleRegexes: ["Private"],
            includeExecPatterns: ["wezterm"],
            excludeExecPatterns: ["1password"]
        )
        let data = try JSONEncoder().encode(snippet)
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: data)
        XCTAssertEqual(decoded.includeWindowTitleRegexes, ["GitHub|Pull Request"])
        XCTAssertEqual(decoded.excludeWindowTitleRegexes, ["Private"])
        XCTAssertEqual(decoded.includeExecPatterns, ["wezterm"])
        XCTAssertEqual(decoded.excludeExecPatterns, ["1password"])
    }

    // MARK: - ScopePatternMatcher & Precompiled Snapshot Matching

    func testScopePatternMatcherSupportsRegexPrefixAndFailsClosedOnInvalidRegex() {
        XCTAssertTrue(ScopePatternMatcher.matchesWindowTitle("PR #42 - GitHub", pattern: "regex:GitHub|GitLab"))
        XCTAssertTrue(ScopePatternMatcher.matchesWindowTitle("pr #42 - github", pattern: "regex:GitHub|GitLab"))
        XCTAssertFalse(ScopePatternMatcher.matchesWindowTitle("Local Docs", pattern: "regex:GitHub|GitLab"))
        // Unsupported lookaround fails closed instead of crashing or matching.
        XCTAssertFalse(ScopePatternMatcher.matchesWindowTitle("GitHub", pattern: "regex:(?=Git)Hub"))
        // Plain glob patterns remain unaffected.
        XCTAssertTrue(ScopePatternMatcher.matchesWindowTitle("My PR - GitHub", pattern: "*GitHub*"))
    }

    func testAbbreviationMatcherUsesPrecompiledRegexAndExecScopes() {
        let regexSnippet = SnippetModel(
            title: "GitHub PR",
            triggerKeyword: ";pr",
            replacementText: "LGTM",
            includeApps: ["com.microsoft.VSCode"],
            includeWindowTitleRegexes: ["GitHub|Pull Request"],
            excludeWindowTitleRegexes: ["Draft"]
        )
        let execSnippet = SnippetModel(
            title: "WezTerm Helper",
            triggerKeyword: ";wz",
            replacementText: "wez-ok",
            includeExecPatterns: ["wezterm"]
        )
        let snapshot = SnippetMatchSnapshot(snippets: [regexSnippet, execSnippet])
        let matcher = snapshot.matcher

        // Matching app + title regex succeeds.
        let matchingContext = ScopeMatchContext(
            bundleID: "com.microsoft.VSCode",
            windowTitle: "Review Pull Request #99",
            browserURL: nil,
            executablePath: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"
        )
        XCTAssertEqual(matcher.match(characters: Array(";pr"), scopeContext: matchingContext)?.snippet.id, regexSnippet.id)

        // Excluded title regex blocks expansion.
        let draftContext = ScopeMatchContext(
            bundleID: "com.microsoft.VSCode",
            windowTitle: "Draft Pull Request #99",
            browserURL: nil
        )
        XCTAssertNil(matcher.match(characters: Array(";pr"), scopeContext: draftContext))

        // Unmatched title regex blocks expansion.
        let unrelatedContext = ScopeMatchContext(
            bundleID: "com.microsoft.VSCode",
            windowTitle: "README.md",
            browserURL: nil
        )
        XCTAssertNil(matcher.match(characters: Array(";pr"), scopeContext: unrelatedContext))

        // Exec-path fallback matches off-main using cached executablePath.
        let wezContext = ScopeMatchContext(
            bundleID: "com.github.wez.wezterm",
            windowTitle: "zsh",
            browserURL: nil,
            executablePath: "/Applications/WezTerm.app/Contents/MacOS/wezterm-gui"
        )
        XCTAssertEqual(matcher.match(characters: Array(";wz"), scopeContext: wezContext)?.snippet.id, execSnippet.id)

        let otherExecContext = ScopeMatchContext(
            bundleID: "com.apple.Terminal",
            windowTitle: "zsh",
            browserURL: nil,
            executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"
        )
        XCTAssertNil(matcher.match(characters: Array(";wz"), scopeContext: otherExecContext))
    }

    func testFoldGroupScopePropagatesRegexAndExecScopes() {
        let snippet = SnippetModel(title: "Item", triggerKeyword: ";it", replacementText: "val")
        let group = SnippetGroup(
            name: "Work",
            includeWindowTitleRegexes: ["Jira|Linear"],
            excludeWindowTitleRegexes: ["Incognito"],
            includeExecPatterns: ["wezterm"],
            excludeExecPatterns: ["1password"],
            snippets: [snippet]
        )
        // A snippet with no include rules of its own takes the group's as its own, the same
        // convention as window titles and URLs.
        var folded = snippet
        SnippetStore.foldGroupScope(of: group, into: &folded)
        XCTAssertEqual(folded.includeWindowTitleRegexes, ["Jira|Linear"])
        XCTAssertNil(folded.foldedGroupIncludeWindowTitleRegexes)
        XCTAssertEqual(folded.excludeWindowTitleRegexes, ["Incognito"])
        XCTAssertEqual(folded.includeExecPatterns, ["wezterm"])
        XCTAssertNil(folded.foldedGroupIncludeExecPatterns)
        XCTAssertEqual(folded.excludeExecPatterns, ["1password"])

        // A snippet with its own include rules keeps them and carries the group's separately,
        // so both must match.
        var scoped = SnippetModel(
            title: "Scoped",
            triggerKeyword: ";sc",
            replacementText: "val",
            includeWindowTitleRegexes: ["Linear"],
            includeExecPatterns: ["kitty"]
        )
        SnippetStore.foldGroupScope(of: group, into: &scoped)
        XCTAssertEqual(scoped.includeWindowTitleRegexes, ["Linear"])
        XCTAssertEqual(scoped.foldedGroupIncludeWindowTitleRegexes, ["Jira|Linear"])
        XCTAssertEqual(scoped.includeExecPatterns, ["kitty"])
        XCTAssertEqual(scoped.foldedGroupIncludeExecPatterns, ["wezterm"])
        XCTAssertEqual(scoped.excludeExecPatterns, ["1password"])
    }

    // MARK: - Espanso config/*.yml Parsing & Path Containment

    func testEspansoImporterParsesConfigRulesActivatesUnderscoreMatchesAndEmitsDiagnostics() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeEspansoConfig-\(UUID().uuidString)", isDirectory: true)
        let matchDir = root.appendingPathComponent("match", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: matchDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        matches:
          - trigger: ":base"
            replace: "base-value"
        """.write(to: matchDir.appendingPathComponent("base.yml"), atomically: true, encoding: .utf8)

        try """
        matches:
          - trigger: ":vs"
            replace: "vscode-only"
        """.write(to: matchDir.appendingPathComponent("_vscode.yml"), atomically: true, encoding: .utf8)

        try """
        matches:
          - trigger: ":wz"
            replace: "wezterm-only"
        """.write(to: matchDir.appendingPathComponent("_wezterm.yml"), atomically: true, encoding: .utf8)

        try """
        matches:
          - trigger: ":orphan"
            replace: "never-referenced"
        """.write(to: matchDir.appendingPathComponent("_orphan.yml"), atomically: true, encoding: .utf8)

        // Resolved app + window-title regex + extra_includes.
        try """
        filter_exec: Code
        filter_title: "GitHub|Pull Request"
        extra_includes:
          - ../match/_vscode.yml
        """.write(to: configDir.appendingPathComponent("vscode.yml"), atomically: true, encoding: .utf8)

        // Unresolved custom executable -> exec fallback + .unresolved proposal.
        try """
        filter_exec: wezterm
        extra_includes:
          - ../match/_wezterm.yml
        """.write(to: configDir.appendingPathComponent("wezterm.yml"), atomically: true, encoding: .utf8)

        // Resolved global mute (`enable: false`).
        try """
        filter_exec: Terminal
        enable: false
        """.write(to: configDir.appendingPathComponent("terminal.yml"), atomically: true, encoding: .utf8)

        // Unsupported regex lookaround -> skipped with .unsupportedScopeRegex.
        try """
        filter_title: "(?=lookahead)secret"
        extra_includes:
          - ../match/_orphan.yml
        """.write(to: configDir.appendingPathComponent("bad_regex.yml"), atomically: true, encoding: .utf8)

        // Path traversal attempt -> refused with .unsafeImportPath.
        try """
        filter_exec: Slack
        extra_includes:
          - ../../etc/passwd
        """.write(to: configDir.appendingPathComponent("escape.yml"), atomically: true, encoding: .utf8)

        // Non-macOS rule -> ignored cleanly.
        try """
        filter_os: windows
        filter_exec: notepad.exe
        enable: false
        """.write(to: configDir.appendingPathComponent("windows.yml"), atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: root)

        // `_vscode.yml` and `_wezterm.yml` were activated; `_orphan.yml` was not.
        let vscodeGroup = try XCTUnwrap(plan.groups.first(where: { $0.name == "_vscode" }))
        XCTAssertEqual(vscodeGroup.includeApps, ["com.microsoft.VSCode"])
        XCTAssertEqual(vscodeGroup.includeWindowTitleRegexes, ["GitHub|Pull Request"])

        let wezGroup = try XCTUnwrap(plan.groups.first(where: { $0.name == "_wezterm" }))
        XCTAssertEqual(wezGroup.includeApps, [])
        XCTAssertEqual(wezGroup.includeExecPatterns, ["wezterm"])

        XCTAssertNil(plan.groups.first(where: { $0.name == "_orphan" }))

        // Proposals: vscode (resolved), wezterm (unresolved), terminal (resolved + global mute),
        // bad_regex (unsupportedRegex), escape (resolved, 0 activated files). windows.yml skipped.
        XCTAssertFalse(plan.appRuleProposals.contains(where: { $0.configName == "windows.yml" }))

        let vscodeProposal = try XCTUnwrap(plan.appRuleProposals.first(where: { $0.configName == "vscode.yml" }))
        XCTAssertEqual(vscodeProposal.status, .resolved)
        XCTAssertEqual(vscodeProposal.resolvedBundleIDs, ["com.microsoft.VSCode"])
        XCTAssertEqual(vscodeProposal.activatedMatchFiles, ["_vscode.yml"])

        let wezProposal = try XCTUnwrap(plan.appRuleProposals.first(where: { $0.configName == "wezterm.yml" }))
        XCTAssertEqual(wezProposal.status, .unresolved)
        XCTAssertEqual(wezProposal.activatedMatchFiles, ["_wezterm.yml"])

        let termProposal = try XCTUnwrap(plan.appRuleProposals.first(where: { $0.configName == "terminal.yml" }))
        XCTAssertEqual(termProposal.status, .resolved)
        XCTAssertTrue(termProposal.disablesExpansion)
        XCTAssertTrue(termProposal.applyGlobalMute)
        XCTAssertEqual(plan.approvedGlobalMuteBundleIDs, ["com.apple.Terminal"])

        let badRegexProposal = try XCTUnwrap(plan.appRuleProposals.first(where: { $0.configName == "bad_regex.yml" }))
        XCTAssertEqual(badRegexProposal.status, .unsupportedRegex)

        // Diagnostics include unreferenced `_orphan.yml`, unsupported regex, and unsafe path.
        XCTAssertTrue(plan.diagnostics.contains(where: {
            $0.reason == .unreferencedUnderscoreMatchFile && $0.title == "_orphan.yml"
        }))
        XCTAssertTrue(plan.diagnostics.contains(where: {
            $0.reason == .unsupportedScopeRegex && $0.title == "bad_regex.yml"
        }))
        XCTAssertTrue(plan.diagnostics.contains(where: {
            $0.reason == .unsafeImportPath && $0.title == "escape.yml"
        }))

        // Test immutable remediations on ImportPlan:
        // 1) Bind wezterm -> com.github.wez.wezterm
        // 2) Toggle terminal.yml global mute off -> moves to group excludeApps
        let remediated = plan.applyingRemediations(
            appRuleRemediations: [
                wezProposal.id: .init(boundBundleIDs: ["com.github.wez.wezterm"]),
                termProposal.id: .init(applyGlobalMute: false)
            ]
        )

        // Base plan stays immutable.
        XCTAssertEqual(plan.approvedGlobalMuteBundleIDs, ["com.apple.Terminal"])
        XCTAssertEqual(remediated.approvedGlobalMuteBundleIDs, [])

        let boundWezGroup = try XCTUnwrap(remediated.groups.first(where: { $0.name == "_wezterm" }))
        XCTAssertEqual(boundWezGroup.includeApps, ["com.github.wez.wezterm"])
        XCTAssertEqual(boundWezGroup.includeExecPatterns, [])

        let baseGroupAfterMuteOff = try XCTUnwrap(remediated.groups.first(where: { $0.name == "base" }))
        XCTAssertTrue(baseGroupAfterMuteOff.excludeApps.contains("com.apple.Terminal"))
    }
}
