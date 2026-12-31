import Foundation
import XCTest
@testable import ExpanderEngine

final class SubgroupScopeInheritanceTests: XCTestCase {

    override func setUp() {
        super.setUp()
        CommandPaletteCatalog.invalidateCache()
        SnippetSearch.invalidateIndexCache()
    }

    override func tearDown() {
        CommandPaletteCatalog.invalidateCache()
        SnippetSearch.invalidateIndexCache()
        super.tearDown()
    }

    // MARK: - Requirement 1: Codable Backward Compatibility & Default Omission

    func testLegacyV3JSONWithoutScopeInheritanceModeDecodesDefault() throws {
        let json = """
        {
          "schemaVersion": 3,
          "secrets": [],
          "groups": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Legacy",
              "snippets": []
            }
          ]
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let doc = try JSONDecoder().decode(SnippetDocument.self, from: data)
        XCTAssertEqual(doc.schemaVersion, 3)
        XCTAssertEqual(doc.groups.count, 1)
        XCTAssertEqual(doc.groups[0].scopeInheritanceMode, .inheritAndRestrict)
    }

    func testDefaultScopeInheritanceModeIsOmittedOnEncode() throws {
        let group = SnippetGroup(name: "Default")
        let data = try JSONEncoder().encode(group)
        let jsonString = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("scopeInheritanceMode"))
    }

    func testOverrideParentScopeRoundTripsThroughCodableAndEquality() throws {
        let root = SnippetGroup(name: "Work", includeApps: ["com.apple.Safari"])
        let child = SnippetGroup(
            name: "Exceptions",
            includeApps: ["com.apple.Terminal"],
            parentID: root.id,
            scopeInheritanceMode: .overrideParentScope
        )
        let data = try JSONEncoder().encode(SnippetDocument(groups: [root, child]))
        let jsonString = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        XCTAssertTrue(jsonString.contains("\"scopeInheritanceMode\":\"overrideParentScope\""))

        let decoded = try JSONDecoder().decode(SnippetDocument.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 3)
        XCTAssertEqual(decoded.groups[0].scopeInheritanceMode, .inheritAndRestrict)
        XCTAssertEqual(decoded.groups[1].scopeInheritanceMode, .overrideParentScope)
        XCTAssertEqual(decoded.groups[1], child)

        var mutated = child
        mutated.scopeInheritanceMode = .inheritAndRestrict
        XCTAssertNotEqual(mutated, child)
    }

    // MARK: - Requirement 2: Centralized Ancestor Resolution

    func testThreeLevelCascadingInheritanceResolvesEnabledQuickSearchScopeAndPolicies() {
        let policy = ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        let root = SnippetGroup(
            name: "Engineering",
            includeApps: ["com.apple.dt.Xcode", "com.microsoft.VSCode", "com.apple.Terminal"],
            excludeApps: ["com.apple.Notes"],
            expansionPolicy: policy,
            caseMode: .adaptToCase
        )
        let child = SnippetGroup(
            name: "Editors",
            includeApps: ["com.apple.dt.Xcode", "com.microsoft.VSCode"],
            includeWindowTitles: ["DevType"],
            parentID: root.id
        )
        let grandchild = SnippetGroup(
            name: "Swift",
            excludeApps: ["com.microsoft.VSCode"],
            includeWindowTitles: ["SnippetModel"],
            caseMode: .ignoreCase,
            parentID: child.id
        )

        let tree = SnippetGroupTree(groups: [root, child, grandchild])
        let resolved = tree.resolvedRules(for: grandchild.id)
        XCTAssertNotNil(resolved)
        XCTAssertTrue(resolved?.effectiveEnabled == true)
        XCTAssertTrue(resolved?.effectiveIncludeInQuickSearch == true)
        XCTAssertEqual(resolved?.activeScopeGroups.map(\.id), [root.id, child.id, grandchild.id])
        XCTAssertEqual(resolved?.effectiveExpansionPolicy, policy)
        XCTAssertEqual(resolved?.effectiveCaseMode, .ignoreCase)
        XCTAssertEqual(resolved?.isOverridingParentScope, false)

        // Xcode + both window title layers matches.
        XCTAssertTrue(
            resolved?.appliesTo(
                context: ScopeMatchContext(
                    bundleID: "com.apple.dt.Xcode",
                    windowTitle: "DevType — SnippetModel.swift"
                )
            ) == true
        )
        // Missing one of the inherited window title layers fails.
        XCTAssertFalse(
            resolved?.appliesTo(
                context: ScopeMatchContext(
                    bundleID: "com.apple.dt.Xcode",
                    windowTitle: "SnippetModel.swift"
                )
            ) == true
        )
        // VSCode excluded by grandchild fails.
        XCTAssertFalse(
            resolved?.appliesTo(
                context: ScopeMatchContext(
                    bundleID: "com.microsoft.VSCode",
                    windowTitle: "DevType — SnippetModel.swift"
                )
            ) == true
        )
        // Terminal not allowed by child fails.
        XCTAssertFalse(
            resolved?.appliesTo(
                context: ScopeMatchContext(
                    bundleID: "com.apple.Terminal",
                    windowTitle: "DevType — SnippetModel.swift"
                )
            ) == true
        )
    }

    func testDisabledAncestorAlwaysDisablesSubgroupEvenWithOverrideParentScope() {
        let root = SnippetGroup(
            name: "Work",
            enabled: false,
            includeApps: ["com.apple.Safari"]
        )
        let child = SnippetGroup(
            name: "OverrideChild",
            enabled: true,
            includeApps: ["com.apple.Terminal"],
            snippets: [SnippetModel(title: "Deploy", triggerKeyword: ";dep", replacementText: "./deploy.sh")],
            parentID: root.id,
            scopeInheritanceMode: .overrideParentScope
        )
        let grandchild = SnippetGroup(
            name: "Grandchild",
            enabled: true,
            snippets: [SnippetModel(title: "Test", triggerKeyword: ";tst", replacementText: "swift test")],
            parentID: child.id
        )

        let tree = SnippetGroupTree(groups: [root, child, grandchild])
        XCTAssertEqual(tree.resolvedRules(for: child.id)?.effectiveEnabled, false)
        XCTAssertEqual(tree.resolvedRules(for: grandchild.id)?.effectiveEnabled, false)

        let expandable = SnippetStore.expandableSnippets(in: [root, child, grandchild])
        XCTAssertTrue(expandable.allSatisfy { !$0.enabled })
    }

    func testIncludeInQuickSearchAndsAcrossAncestorsEvenWithOverrideParentScope() {
        let root = SnippetGroup(
            name: "Autocorrect",
            includeInQuickSearch: false
        )
        let child = SnippetGroup(
            name: "Code",
            parentID: root.id,
            includeInQuickSearch: true,
            scopeInheritanceMode: .overrideParentScope
        )
        let tree = SnippetGroupTree(groups: [root, child])
        XCTAssertEqual(tree.resolvedRules(for: child.id)?.effectiveIncludeInQuickSearch, false)
    }

    func testOverrideParentScopeStopsAtNearestOverrideBoundary() {
        let root = SnippetGroup(
            name: "Root",
            includeApps: ["com.apple.Safari"]
        )
        let level2 = SnippetGroup(
            name: "Level2",
            includeApps: ["com.apple.Terminal", "com.googlecode.iterm2"],
            parentID: root.id,
            scopeInheritanceMode: .overrideParentScope
        )
        let level3 = SnippetGroup(
            name: "Level3",
            excludeApps: ["com.googlecode.iterm2"],
            parentID: level2.id,
            scopeInheritanceMode: .inheritAndRestrict
        )

        let tree = SnippetGroupTree(groups: [root, level2, level3])
        let resolvedL2 = tree.resolvedRules(for: level2.id)
        XCTAssertEqual(resolvedL2?.activeScopeGroups.map(\.id), [level2.id])
        XCTAssertEqual(resolvedL2?.isOverridingParentScope, true)
        XCTAssertEqual(resolvedL2?.appliesTo(bundleID: "com.apple.Terminal"), true)
        XCTAssertEqual(resolvedL2?.appliesTo(bundleID: "com.apple.Safari"), false)

        // Level 3 inherits from Level 2 (the override boundary), NOT from Root.
        let resolvedL3 = tree.resolvedRules(for: level3.id)
        XCTAssertEqual(resolvedL3?.activeScopeGroups.map(\.id), [level2.id, level3.id])
        XCTAssertEqual(resolvedL3?.isOverridingParentScope, false)
        XCTAssertEqual(resolvedL3?.appliesTo(bundleID: "com.apple.Terminal"), true)
        XCTAssertEqual(resolvedL3?.appliesTo(bundleID: "com.googlecode.iterm2"), false)
        XCTAssertEqual(resolvedL3?.appliesTo(bundleID: "com.apple.Safari"), false)
    }

    func testLevel3OverrideIgnoresBothRootAndLevel2Scopes() {
        let root = SnippetGroup(name: "Root", includeApps: ["com.apple.Safari"])
        let level2 = SnippetGroup(
            name: "Level2",
            includeWindowTitles: ["Docs"],
            parentID: root.id
        )
        let level3 = SnippetGroup(
            name: "Level3",
            parentID: level2.id,
            scopeInheritanceMode: .overrideParentScope
        )

        let tree = SnippetGroupTree(groups: [root, level2, level3])
        let resolvedL3 = tree.resolvedRules(for: level3.id)
        XCTAssertEqual(resolvedL3?.activeScopeGroups.map(\.id), [level3.id])
        XCTAssertEqual(resolvedL3?.hasAnyScope, false)
        XCTAssertEqual(resolvedL3?.appliesTo(bundleID: "com.apple.Notes"), true)
    }

    // MARK: - Requirement 3 & 5: Multi-Layer Conjunctive Allowlists & CompiledScopeRules

    func testMultiLayerWindowTitleURLAndExecAllowlistsEvaluateConjunctivelyInCompiledScopeRules() {
        let root = SnippetGroup(
            name: "BrowserWork",
            includeWindowTitles: ["GitHub"],
            includeURLs: ["github.com"],
            includeExecPatterns: ["Safari|Chrome"]
        )
        let child = SnippetGroup(
            name: "PullRequests",
            includeWindowTitleRegexes: ["PR #[0-9]+"],
            includeURLs: ["github.com/org/repo"],
            includeExecPatterns: ["Safari"],
            snippets: [
                SnippetModel(
                    title: "LGTM",
                    triggerKeyword: ";lgtm",
                    replacementText: "Looks good to me!",
                    includeWindowTitles: ["Files changed"],
                    includeURLs: ["*/pull/*"]
                )
            ],
            parentID: root.id
        )

        let expandable = SnippetStore.expandableSnippets(in: [root, child])
        XCTAssertEqual(expandable.count, 1)
        let folded = expandable[0]
        XCTAssertEqual(folded.foldedGroupIncludeWindowTitleLayers.count, 2)
        XCTAssertEqual(folded.foldedGroupIncludeURLLayers.count, 2)
        // The snippet has no executable rule of its own, so the root's list becomes its base list.
        XCTAssertEqual(folded.includeExecPatterns, ["Safari|Chrome"])
        XCTAssertEqual(folded.foldedGroupIncludeExecPatternLayers, [["Safari"]])

        let compiled = CompiledScopeRules(snippet: folded)
        XCTAssertTrue(CompiledScopeRules.needsCompilation(for: folded))

        // Satisfies root + child + snippet across all three dimensions.
        let matching = ScopeMatchContext(
            bundleID: "com.apple.Safari",
            windowTitle: "GitHub — PR #42 — Files changed",
            browserURL: "https://github.com/org/repo/pull/42",
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
        )
        XCTAssertTrue(folded.appliesTo(context: matching))
        XCTAssertTrue(folded.appliesTo(context: matching, compiledScope: compiled))

        // Missing root window title ("GitHub").
        let missingRootTitle = ScopeMatchContext(
            bundleID: "com.apple.Safari",
            windowTitle: "PR #42 — Files changed",
            browserURL: "https://github.com/org/repo/pull/42",
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
        )
        XCTAssertFalse(folded.appliesTo(context: missingRootTitle))
        XCTAssertFalse(folded.appliesTo(context: missingRootTitle, compiledScope: compiled))

        // Missing child regex ("PR #[0-9]+").
        let missingChildRegex = ScopeMatchContext(
            bundleID: "com.apple.Safari",
            windowTitle: "GitHub — Issues — Files changed",
            browserURL: "https://github.com/org/repo/pull/42",
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
        )
        XCTAssertFalse(folded.appliesTo(context: missingChildRegex))
        XCTAssertFalse(folded.appliesTo(context: missingChildRegex, compiledScope: compiled))

        // Missing child URL ("github.com/org/repo").
        let missingChildURL = ScopeMatchContext(
            bundleID: "com.apple.Safari",
            windowTitle: "GitHub — PR #42 — Files changed",
            browserURL: "https://github.com/other/repo/pull/42",
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
        )
        XCTAssertFalse(folded.appliesTo(context: missingChildURL))
        XCTAssertFalse(folded.appliesTo(context: missingChildURL, compiledScope: compiled))

        // Missing child exec ("Safari", only matches root "Chrome").
        let missingChildExec = ScopeMatchContext(
            bundleID: "com.google.Chrome",
            windowTitle: "GitHub — PR #42 — Files changed",
            browserURL: "https://github.com/org/repo/pull/42",
            executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        )
        XCTAssertFalse(folded.appliesTo(context: missingChildExec))
        XCTAssertFalse(folded.appliesTo(context: missingChildExec, compiledScope: compiled))
    }

    func testInvalidRegexInAnyFoldedLayerFailsClosed() {
        let root = SnippetGroup(
            name: "Root",
            includeWindowTitleRegexes: ["[invalid("]
        )
        let child = SnippetGroup(
            name: "Child",
            includeWindowTitleRegexes: ["Valid"],
            snippets: [SnippetModel(title: "Hi", triggerKeyword: ";hi", replacementText: "Hello")],
            parentID: root.id
        )

        let folded = SnippetStore.expandableSnippets(in: [root, child])[0]
        let compiled = CompiledScopeRules(snippet: folded)
        let ctx = ScopeMatchContext(bundleID: "com.apple.Safari", windowTitle: "Valid")
        XCTAssertFalse(folded.appliesTo(context: ctx))
        XCTAssertFalse(folded.appliesTo(context: ctx, compiledScope: compiled))
    }

    func testDisjointParentAndSubgroupIncludeAppsMatchNothing() {
        let root = SnippetGroup(name: "Root", includeApps: ["com.apple.Safari"])
        let child = SnippetGroup(
            name: "Child",
            includeApps: ["com.apple.Terminal"],
            snippets: [SnippetModel(title: "Hi", triggerKeyword: ";hi", replacementText: "Hello")],
            parentID: root.id
        )

        // An empty intersection would read as "everywhere", so the matcher copy is disabled instead.
        XCTAssertFalse(SnippetStore.expandableSnippets(in: [root, child])[0].enabled)
        let rules = SnippetGroupTree(groups: [root, child]).resolvedRules(for: child.id)
        for bundleID in ["com.apple.Safari", "com.apple.Terminal", "com.apple.Notes"] {
            XCTAssertEqual(rules?.appliesTo(bundleID: bundleID), false, bundleID)
        }
    }

    // MARK: - Requirement 4: Policy & Case Mode Inheritance

    func testExpansionPolicyAndCaseModeInheritFromNearestDefiningAncestorAndRespectSnippetOverrides() {
        let rootPolicy = ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .whitespaceOnly)
        let root = SnippetGroup(
            name: "Root",
            expansionPolicy: rootPolicy,
            caseMode: .adaptToCase
        )
        let inheritedSnippet = SnippetModel(title: "Inherited", triggerKeyword: "sig", replacementText: "Best")
        let overriddenSnippet = SnippetModel(
            title: "Overridden",
            triggerKeyword: "imm",
            replacementText: "Now",
            caseModeOverride: .caseSensitive,
            delimiterModeOverride: .immediate
        )
        let child = SnippetGroup(
            name: "Child",
            snippets: [inheritedSnippet, overriddenSnippet],
            parentID: root.id
        )

        let expandable = SnippetStore.expandableSnippets(in: [root, child])
        let foldedInherited = expandable.first(where: { $0.id == inheritedSnippet.id })
        let foldedOverridden = expandable.first(where: { $0.id == overriddenSnippet.id })

        XCTAssertEqual(foldedInherited?.foldedExpansionPolicy, rootPolicy)
        XCTAssertEqual(foldedInherited?.resolvedDelimiterMode(forTrigger: "sig", policy: rootPolicy), .abandonDelimiter)
        XCTAssertEqual(foldedInherited?.isCaseSensitive, false)
        XCTAssertEqual(foldedInherited?.propagateCase, true)

        XCTAssertEqual(foldedOverridden?.resolvedDelimiterMode(forTrigger: "imm", policy: rootPolicy), .immediate)
        XCTAssertEqual(foldedOverridden?.isCaseSensitive, true)
        XCTAssertEqual(foldedOverridden?.propagateCase, false)
    }

    // MARK: - Requirement 6: Quick Search & SnippetSearch

    func testQuickSearchRespectsInheritedDisabledQuickSearchFlagAndScopeOverride() {
        let disabledRoot = SnippetGroup(name: "DisabledRoot", enabled: false)
        let childUnderDisabled = SnippetGroup(
            name: "ChildUnderDisabled",
            snippets: [SnippetModel(title: "Alpha Disabled", triggerKeyword: ";ad", replacementText: "A")],
            parentID: disabledRoot.id,
            scopeInheritanceMode: .overrideParentScope
        )

        let hiddenRoot = SnippetGroup(name: "HiddenRoot", includeInQuickSearch: false)
        let childUnderHidden = SnippetGroup(
            name: "ChildUnderHidden",
            snippets: [SnippetModel(title: "Beta Hidden", triggerKeyword: ";bh", replacementText: "B")],
            parentID: hiddenRoot.id,
            scopeInheritanceMode: .overrideParentScope
        )

        let scopedRoot = SnippetGroup(name: "SafariOnly", includeApps: ["com.apple.Safari"])
        let inheritedChild = SnippetGroup(
            name: "SafariChild",
            snippets: [SnippetModel(title: "Gamma Inherited", triggerKeyword: ";gi", replacementText: "C")],
            parentID: scopedRoot.id
        )
        let overrideChild = SnippetGroup(
            name: "TerminalOverride",
            includeApps: ["com.apple.Terminal"],
            snippets: [SnippetModel(title: "Delta Override", triggerKeyword: ";do", replacementText: "D")],
            parentID: scopedRoot.id,
            scopeInheritanceMode: .overrideParentScope
        )

        let groups = [
            disabledRoot,
            childUnderDisabled,
            hiddenRoot,
            childUnderHidden,
            scopedRoot,
            inheritedChild,
            overrideChild
        ]

        // SnippetSearch excludes snippets under a disabled ancestor.
        XCTAssertTrue(SnippetSearch.run(query: "Alpha", in: groups, includeDisabled: false).isEmpty)
        XCTAssertFalse(SnippetSearch.run(query: "Beta", in: groups, includeDisabled: false).isEmpty)

        func paletteHits(_ query: String) -> [SearchHit] {
            CommandPaletteCatalog.buildRows(
                query: query,
                groups: groups,
                loc: .shared,
                commandLimit: 0,
                scopeContext: ScopeMatchContext(bundleID: "com.apple.Terminal")
            ).compactMap { row in
                if case .snippet(let hit) = row { return hit }
                return nil
            }
        }

        // CommandPaletteCatalog in Terminal: a disabled or hidden ancestor drops the snippet, the
        // override is in scope, and the inherited Safari limit puts its snippet out of scope.
        XCTAssertTrue(paletteHits("Alpha").isEmpty)
        XCTAssertTrue(paletteHits("Beta").isEmpty)
        XCTAssertEqual(paletteHits("Delta").map(\.id), [overrideChild.snippets[0].id])
        XCTAssertEqual(paletteHits("Delta").first?.isOutOfScope, false)
        XCTAssertEqual(paletteHits("Gamma").map(\.id), [inheritedChild.snippets[0].id])
        XCTAssertEqual(paletteHits("Gamma").first?.isOutOfScope, true)

        // Browsing without a query lists only what can fire in the frontmost app.
        XCTAssertEqual(paletteHits("").map(\.id), [overrideChild.snippets[0].id])
    }

    func testExportsSkipSnippetsUnderDisabledAncestor() {
        let root = SnippetGroup(name: "Root", enabled: false)
        let child = SnippetGroup(
            name: "Child",
            snippets: [SnippetModel(title: "Hidden", triggerKeyword: ";hid", replacementText: "nested-disabled")],
            parentID: root.id
        )

        XCTAssertFalse(
            SnippetExporter.csv(from: [root, child], options: .init(includeDisabled: false)).contains("nested-disabled")
        )
        XCTAssertTrue(
            SnippetExporter.csv(from: [root, child], options: .init(includeDisabled: true)).contains("nested-disabled")
        )
    }

    // MARK: - Requirement 7: Trigger Conflict Detection

    func testTriggerConflictsRespectInheritedAndOverriddenSubgroupScopes() {
        let safariRoot = SnippetGroup(name: "SafariRoot", includeApps: ["com.apple.Safari"])
        let safariChild = SnippetGroup(
            name: "SafariChild",
            snippets: [SnippetModel(title: "S1", triggerKeyword: ";dup", replacementText: "One")],
            parentID: safariRoot.id
        )
        let terminalGroup = SnippetGroup(
            name: "TerminalGroup",
            includeApps: ["com.apple.Terminal"],
            snippets: [SnippetModel(title: "T1", triggerKeyword: ";dup", replacementText: "Two")]
        )

        // Inheriting SafariRoot makes SafariChild disjoint from TerminalGroup -> no conflict.
        XCTAssertTrue(SnippetStore.triggerConflicts(in: [safariRoot, safariChild, terminalGroup]).isEmpty)

        // Switching SafariChild to overrideParentScope (unscoped) makes it overlap TerminalGroup -> conflict!
        var overridingChild = safariChild
        overridingChild.scopeInheritanceMode = .overrideParentScope
        let conflicts = SnippetStore.triggerConflicts(in: [safariRoot, overridingChild, terminalGroup])
        XCTAssertEqual(conflicts.count, 1)

        // Candidate check for a snippet inside overridingChild detects the conflict with TerminalGroup.
        let candidate = SnippetModel(title: "New", triggerKeyword: ";dup", replacementText: "Three")
        let candidateConflict = SnippetStore.triggerConflict(
            for: candidate,
            in: [safariRoot, overridingChild, terminalGroup],
            groupID: overridingChild.id
        )
        XCTAssertNotNil(candidateConflict)

        // Disabled ancestor suppresses conflict detection even when subgroup overrides scope.
        var disabledRoot = safariRoot
        disabledRoot.enabled = false
        XCTAssertTrue(SnippetStore.triggerConflicts(in: [disabledRoot, overridingChild, terminalGroup]).isEmpty)
    }

    // MARK: - Requirement 9: Library Export/Import Round-Trip

    func testImportGroupsPreservesScopeInheritanceModeAcrossMergeAndReplace() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-subgroup-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let root = SnippetGroup(name: "Work", includeApps: ["com.apple.Safari"])
        let child = SnippetGroup(
            name: "TerminalTools",
            includeApps: ["com.apple.Terminal"],
            snippets: [SnippetModel(title: "Status", triggerKeyword: ";gs", replacementText: "git status")],
            parentID: root.id,
            scopeInheritanceMode: .overrideParentScope
        )

        _ = store.importGroups([root, child], mode: .replaceGroup)
        let loaded = store.loadGroups()
        let loadedChild = try XCTUnwrap(loaded.first(where: { $0.name == "TerminalTools" }))
        XCTAssertEqual(loadedChild.scopeInheritanceMode, .overrideParentScope)

        // Merging an incoming group with .overrideParentScope into an existing .inheritAndRestrict group preserves override.
        var resetChild = child
        resetChild.scopeInheritanceMode = .inheritAndRestrict
        _ = store.importGroups([root, resetChild], mode: .replaceGroup)
        XCTAssertEqual(
            store.loadGroups().first(where: { $0.name == "TerminalTools" })?.scopeInheritanceMode,
            .inheritAndRestrict
        )

        _ = store.importGroups([child], mode: .merge)
        XCTAssertEqual(
            store.loadGroups().first(where: { $0.name == "TerminalTools" })?.scopeInheritanceMode,
            .overrideParentScope
        )
    }
}
