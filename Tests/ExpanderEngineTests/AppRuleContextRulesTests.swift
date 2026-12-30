import Foundation
import XCTest
@testable import ExpanderEngine

final class AppRuleContextRulesTests: XCTestCase {

    private func makeTempDir(prefix: String = "DevTypeContextRules") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in dir: URL) -> AppRuleStore {
        AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
    }

    // MARK: - Backward Compatibility (v1 app-rules.json)

    func testBackwardCompatibilityWithV1AppRulesJSON() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        let v1JSON = """
        {
          "version": 1,
          "filterMode": "allExcept",
          "globalInjectionPolicy": {
            "backend": "auto"
          },
          "rules": {
            "com.apple.Terminal": {
              "enabled": false
            }
          }
        }
        """
        try Data(v1JSON.utf8).write(to: fileURL)

        let store = makeStore(in: dir)
        XCTAssertEqual(store.currentSnapshot().version, AppRuleStore.schemaVersion)
        XCTAssertTrue(store.allContextRules().isEmpty)
        XCTAssertTrue(store.isBlocked("com.apple.Terminal"))
        XCTAssertFalse(store.isBlocked("com.apple.Safari"))

        // Encoding a snapshot with empty contextRules omits the key for v1 compatibility.
        let encoded = try JSONEncoder().encode(store.currentSnapshot())
        let encodedString = try XCTUnwrap(String(bytes: encoded, encoding: .utf8))
        XCTAssertFalse(encodedString.contains("contextRules"))
    }

    // MARK: - Specificity Precedence & Tie-Breaking

    func testContextRuleSpecificityPrecedenceAndArrayOrderTieBreaking() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = makeStore(in: dir)
        // Base per-app rule blocks Chrome.
        store.setRule(AppRule(enabled: false), for: "com.google.Chrome")

        // Broader URL-only rule allows github.com across any browser.
        let urlOnlyRule = AppContextRule(
            urlPattern: "github.com/*",
            rule: AppRule(
                enabled: true,
                injectionPolicy: AppInjectionPolicy(backend: .unicode)
            )
        )
        // More specific bundle + URL rule blocks github.com/settings in Chrome.
        let bundleAndURLRule = AppContextRule(
            bundleID: "com.google.Chrome",
            urlPattern: "github.com/settings*",
            rule: AppRule(
                enabled: false,
                injectionPolicy: AppInjectionPolicy(backend: .clipboard)
            )
        )
        // Most specific bundle + URL + window-title regex rule re-enables for a specific tab title.
        let tripleRule = AppContextRule(
            bundleID: "com.google.Chrome",
            urlPattern: "github.com/settings*",
            windowTitlePattern: "regex:^SSH keys",
            rule: AppRule(
                enabled: true,
                injectionPolicy: AppInjectionPolicy(backend: .unicode, forcePlainText: true)
            )
        )

        XCTAssertTrue(store.upsertContextRule(urlOnlyRule))
        XCTAssertTrue(store.upsertContextRule(bundleAndURLRule))
        XCTAssertTrue(store.upsertContextRule(tripleRule))

        // Base Chrome without matching URL stays blocked.
        XCTAssertTrue(store.isBlocked("com.google.Chrome", windowTitle: "New Tab", browserURL: "https://example.com"))

        // URL-only rule overrides base Chrome rule.
        XCTAssertFalse(
            store.isBlocked("com.google.Chrome", windowTitle: "Repo", browserURL: "https://github.com/org/repo")
        )
        XCTAssertEqual(
            store.resolvedInjectionPolicy(
                for: "com.google.Chrome",
                windowTitle: "Repo",
                browserURL: "https://github.com/org/repo"
            ).backend,
            .unicode
        )

        // Bundle + URL rule beats URL-only rule.
        XCTAssertTrue(
            store.isBlocked("com.google.Chrome", windowTitle: "Settings", browserURL: "https://github.com/settings/profile")
        )
        XCTAssertEqual(
            store.resolvedInjectionPolicy(
                for: "com.google.Chrome",
                windowTitle: "Settings",
                browserURL: "https://github.com/settings/profile"
            ).backend,
            .clipboard
        )

        // Triple-constrained rule beats bundle + URL rule.
        XCTAssertFalse(
            store.isBlocked(
                "com.google.Chrome",
                windowTitle: "SSH keys — GitHub",
                browserURL: "https://github.com/settings/keys"
            )
        )
        let triplePolicy = store.resolvedInjectionPolicy(
            for: "com.google.Chrome",
            windowTitle: "SSH keys — GitHub",
            browserURL: "https://github.com/settings/keys"
        )
        XCTAssertEqual(triplePolicy.backend, .unicode)
        XCTAssertEqual(triplePolicy.forcePlainText, true)

        // Equal-specificity tie-breaking follows array order and updates after moveContextRule.
        let tieDir = try makeTempDir(prefix: "DevTypeTieBreak")
        defer { try? FileManager.default.removeItem(at: tieDir) }
        let tieStore = makeStore(in: tieDir)

        let first = AppContextRule(
            urlPattern: "*.example.com",
            rule: AppRule(enabled: false)
        )
        let second = AppContextRule(
            urlPattern: "app.example.com",
            rule: AppRule(enabled: true)
        )
        XCTAssertTrue(tieStore.upsertContextRule(first))
        XCTAssertTrue(tieStore.upsertContextRule(second))
        XCTAssertTrue(
            tieStore.isBlocked("com.google.Chrome", windowTitle: nil, browserURL: "https://app.example.com/home")
        )

        tieStore.moveContextRule(fromIndex: 1, toIndex: 0)
        XCTAssertFalse(
            tieStore.isBlocked("com.google.Chrome", windowTitle: nil, browserURL: "https://app.example.com/home")
        )
    }

    // MARK: - Allowlist Mode & Delivery / AI / Expansion Overrides

    func testContextRuleOverridesInOnlyListedModeAndDeliveryStores() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = makeStore(in: dir)
        store.setFilterMode(.onlyListed)

        // In .onlyListed mode, apps are blocked unless an enabled rule matches.
        XCTAssertTrue(store.isBlocked("com.google.Chrome", windowTitle: "Docs", browserURL: "https://docs.google.com/doc"))

        let docsRule = AppContextRule(
            urlPattern: "docs.google.com/*",
            rule: AppRule(
                enabled: true,
                expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
                injectionPolicy: AppInjectionPolicy(backend: .clipboard, forcePlainText: true),
                aiEgressPolicy: .localOnly
            )
        )
        XCTAssertTrue(store.upsertContextRule(docsRule))

        XCTAssertFalse(store.isBlocked("com.google.Chrome", windowTitle: "Docs", browserURL: "https://docs.google.com/doc"))
        XCTAssertTrue(store.isExpansionAllowed("com.google.Chrome", windowTitle: "Docs", browserURL: "https://docs.google.com/doc"))
        XCTAssertEqual(
            store.expansionPolicy(
                for: "com.google.Chrome",
                windowTitle: "Docs",
                browserURL: "https://docs.google.com/doc"
            ),
            ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        )
        XCTAssertEqual(
            store.resolvedAIEgressPolicy(
                for: "com.google.Chrome",
                windowTitle: "Docs",
                browserURL: "https://docs.google.com/doc"
            ),
            .localOnly
        )

        let policyStore = AppInjectionPolicyStore(ruleStore: store)
        let resolved = policyStore.resolvedPolicy(
            for: "com.google.Chrome",
            windowTitle: "Docs",
            browserURL: "https://docs.google.com/doc"
        )
        XCTAssertEqual(resolved.backend, .clipboard)
        XCTAssertEqual(resolved.forcePlainText, true)
    }

    // MARK: - Validation & Safety Guardrails

    func testContextRuleRejectsEmptySelfBundleAndUnsupportedRegex() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = makeStore(in: dir)

        // Empty context rule rejected.
        XCTAssertFalse(store.upsertContextRule(AppContextRule(rule: AppRule(enabled: false))))

        // DevType's own bundle ID rejected.
        XCTAssertFalse(
            store.upsertContextRule(
                AppContextRule(
                    bundleID: "COM.DEVTYPE.DEVTYPE",
                    windowTitlePattern: "Preferences",
                    rule: AppRule(enabled: false)
                )
            )
        )

        // Unsupported PCRE lookahead syntax rejected via LinearRegex.compile.
        let invalidRegexRule = AppContextRule(
            windowTitlePattern: "regex:(?=secret)vault",
            rule: AppRule(enabled: false)
        )
        XCTAssertFalse(store.upsertContextRule(invalidRegexRule))
        if case .success = AppRuleStore.validateWindowTitlePattern("regex:(?=secret)vault") {
            XCTFail("Expected LinearRegex validation failure for lookahead syntax")
        }

        // Valid LinearRegex pattern succeeds and matches.
        let validRegexRule = AppContextRule(
            windowTitlePattern: "regex:^1Password\\b",
            rule: AppRule(enabled: false)
        )
        XCTAssertTrue(store.upsertContextRule(validRegexRule))
        XCTAssertTrue(store.isBlocked("com.example.App", windowTitle: "1Password Vault", browserURL: nil))
        XCTAssertFalse(store.isBlocked("com.example.App", windowTitle: "Notes", browserURL: nil))
        XCTAssertTrue(store.allContextRules().count == 1)
    }

    // MARK: - Browser URL Resolution Demand Policy

    func testBrowserURLResolutionPolicyTriggersForURLAppRulesAndSkipsWhenAbsent() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = makeStore(in: dir)
        let policy = BrowserURLResolutionPolicy()
        let plainSnapshot = SnippetMatchSnapshot(snippets: [
            SnippetModel(title: "Plain", triggerKeyword: ":pl", replacementText: "plain")
        ])

        // No URL-scoped snippets, no AI, no URL context rules -> .skip (never triggers Automation prompt).
        XCTAssertFalse(store.requiresBrowserURLResolution(for: "com.google.Chrome", currentlyMuted: false))
        XCTAssertEqual(
            policy.decision(
                bundleID: "com.google.Chrome",
                snapshot: plainSnapshot,
                isAIEnabled: false,
                isMuted: false,
                isSecureInputActive: false,
                hasURLAppRules: false
            ),
            .skip
        )

        // Add a global URL context rule -> triggers .resolve(.snippetScoped).
        XCTAssertTrue(
            store.upsertContextRule(
                AppContextRule(urlPattern: "bank.example.com", rule: AppRule(enabled: false))
            )
        )
        XCTAssertTrue(store.hasURLContextRules(for: "com.google.Chrome"))
        XCTAssertTrue(store.requiresBrowserURLResolution(for: "com.google.Chrome", currentlyMuted: false))
        XCTAssertEqual(
            policy.decision(
                bundleID: "com.google.Chrome",
                snapshot: plainSnapshot,
                isAIEnabled: false,
                isMuted: false,
                isSecureInputActive: false,
                hasURLAppRules: true
            ),
            .resolve(.snippetScoped)
        )

        // Even when the browser itself is muted, an allow URL context rule requires URL resolution.
        store.setRule(AppRule(enabled: false), for: "com.google.Chrome")
        XCTAssertFalse(store.requiresBrowserURLResolution(for: "com.google.Chrome", currentlyMuted: true))
        XCTAssertTrue(
            store.upsertContextRule(
                AppContextRule(
                    bundleID: "com.google.Chrome",
                    urlPattern: "docs.google.com/*",
                    rule: AppRule(enabled: true)
                )
            )
        )
        XCTAssertTrue(store.requiresBrowserURLResolution(for: "com.google.Chrome", currentlyMuted: true))
        XCTAssertEqual(
            policy.decision(
                bundleID: "com.google.Chrome",
                snapshot: plainSnapshot,
                isAIEnabled: false,
                isMuted: true,
                isSecureInputActive: false,
                hasURLAppRules: true
            ),
            .resolve(.snippetScoped)
        )
    }

    // MARK: - Espanso filter_title Import Conversion

    func testEspansoFilterTitleDisableConfigCreatesGlobalContextRuleProposal() throws {
        let dir = try makeTempDir(prefix: "DevTypeEspansoContextImport")
        defer { try? FileManager.default.removeItem(at: dir) }

        let configDir = dir.appendingPathComponent("config", isDirectory: true)
        let matchDir = dir.appendingPathComponent("match", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: matchDir, withIntermediateDirectories: true)

        let configYAML = """
        filter_title: "Private|Incognito"
        enable: false
        """
        try Data(configYAML.utf8).write(to: configDir.appendingPathComponent("private.yml"))

        let matchYAML = """
        matches:
          - trigger: ":hi"
            replace: "Hello"
        """
        try Data(matchYAML.utf8).write(to: matchDir.appendingPathComponent("base.yml"))

        let plan = try SnippetImporter.planImport(from: dir, existingGroups: [])
        XCTAssertEqual(plan.appRuleProposals.count, 1)
        let proposal = try XCTUnwrap(plan.appRuleProposals.first)
        XCTAssertTrue(proposal.canApplyGlobalMute)
        XCTAssertTrue(proposal.applyGlobalMute)
        XCTAssertEqual(proposal.filterTitleRegex, "Private|Incognito")

        XCTAssertTrue(plan.approvedGlobalMuteBundleIDs.isEmpty)
        XCTAssertEqual(plan.approvedGlobalContextRules.count, 1)
        let contextRule = try XCTUnwrap(plan.approvedGlobalContextRules.first)
        XCTAssertNil(contextRule.bundleID)
        XCTAssertEqual(contextRule.windowTitlePattern, "regex:Private|Incognito")
        XCTAssertFalse(contextRule.rule.enabled)

        let store = makeStore(in: dir)
        XCTAssertTrue(store.upsertContextRule(contextRule))
        XCTAssertTrue(store.isBlocked("com.google.Chrome", windowTitle: "Incognito Tab", browserURL: nil))
        XCTAssertFalse(store.isBlocked("com.google.Chrome", windowTitle: "Normal Tab", browserURL: nil))
    }
}
