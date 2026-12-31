import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class QuickSearchMuteAndDeliveryGuardTests: XCTestCase {

    // MARK: - Muted-app copy mode downgrade

    func testResolvedModeDowngradesInsertToCopyWhenAppIsMuted() {
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .insert, sourceUnavailability: nil, isMuted: true),
            .copy
        )
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .insert, sourceUnavailability: nil, isMuted: false),
            .insert
        )
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .copy, sourceUnavailability: nil, isMuted: true),
            .copy
        )
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .copySecrets, sourceUnavailability: nil, isMuted: true),
            .copySecrets
        )
    }

    // MARK: - Out-of-scope snippet actions

    func testAvailableActionsOmitsExpandForOutOfScopeSnippets() {
        let regular = SnippetModel(title: "Deploy", triggerKeyword: ";dep", replacementText: "./deploy.sh")
        XCTAssertEqual(
            InlineSearchPanel.availableActions(
                for: regular,
                mode: .insert,
                isOutOfScope: true,
                isSpeechEnabled: true
            ),
            [.copy, .readAloud, .togglePin, .edit, .duplicate, .delete]
        )

        let secret = SnippetModel(title: "Token", triggerKeyword: ";tok", replacementText: "", isSecret: true)
        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: secret, mode: .insert, isOutOfScope: true),
            [.copy]
        )
    }

    // MARK: - Cached ScopeMatchContext capture

    func testCapturedScopeContextUsesCachedFrontmostContextWithoutBlocking() {
        let frontmost = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Safari",
            processID: 42,
            windowTitle: "GitHub PR",
            browserURL: "https://github.com/org/repo"
        )
        let captured = InlineSearchPanel.capturedScopeContext(
            sourceApp: nil,
            frontmostContext: frontmost
        )
        XCTAssertEqual(
            captured,
            ScopeMatchContext(
                bundleID: "com.apple.Safari",
                windowTitle: "GitHub PR",
                browserURL: "https://github.com/org/repo",
                allowPendingURLVerification: false
            )
        )
    }

    // MARK: - Delivery guard for muted apps and out-of-scope snippets

    func testDeliveryGuardRefusesMutedApp() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-mute-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let muteStore = AppMuteStore(fileURL: tempDir.appendingPathComponent("muted-apps.json"))
        muteStore.mute("com.apple.Terminal")

        let snippet = SnippetModel(title: "Hello", triggerKeyword: ";hi", replacementText: "Hello")
        let group = SnippetGroup(name: "General", snippets: [snippet])
        let context = ScopeMatchContext(bundleID: "com.apple.Terminal")

        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: group,
                scopeContext: context,
                muteStore: muteStore
            ),
            .refuseMutedApp(bundleID: "com.apple.Terminal")
        )
    }

    func testDeliveryGuardRefusesMutedSiteAndUnknownPage() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-site-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ruleStore = AppRuleStore(fileURL: tempDir.appendingPathComponent(LibraryPackage.appRulesFileName))
        XCTAssertTrue(ruleStore.upsertContextRule(
            AppContextRule(urlPattern: "github.com", rule: AppRule(enabled: false))
        ))
        let muteStore = AppMuteStore(ruleStore: ruleStore)
        let snippet = SnippetModel(title: "Hello", triggerKeyword: ";hi", replacementText: "Hello")
        func decision(_ url: String?) -> SearchExpansionDeliveryDecision {
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: nil,
                scopeContext: ScopeMatchContext(
                    bundleID: "com.google.Chrome", windowTitle: "Tab", browserURL: url
                ),
                muteStore: muteStore
            )
        }
        XCTAssertEqual(decision("https://github.com/org"), .refuseMutedApp(bundleID: "com.google.Chrome"))
        XCTAssertEqual(decision(nil), .refuseMutedApp(bundleID: "com.google.Chrome"))
        XCTAssertEqual(decision("https://example.com"), .allow)
    }

    func testDeliveryGuardRefusesOutOfScopeGroupAndSnippetAndAllowsInScope() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-scope-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let muteStore = AppMuteStore(fileURL: tempDir.appendingPathComponent("muted-apps.json"))

        let slackSnippet = SnippetModel(title: "Standup", triggerKeyword: ";standup", replacementText: "Update")
        let slackGroup = SnippetGroup(
            name: "Slack",
            includeApps: ["com.tinyspeck.slackmacgap"],
            snippets: [slackSnippet]
        )

        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: slackSnippet,
                group: slackGroup,
                scopeContext: ScopeMatchContext(bundleID: "com.apple.Safari"),
                muteStore: muteStore
            ),
            .refuseOutOfScope(bundleID: "com.apple.Safari")
        )

        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: slackSnippet,
                group: slackGroup,
                scopeContext: ScopeMatchContext(bundleID: "com.tinyspeck.slackmacgap"),
                muteStore: muteStore
            ),
            .allow
        )

        let snippetExcluded = SnippetModel(
            title: "No Slack",
            triggerKeyword: ";noslack",
            replacementText: "Body",
            excludeApps: ["com.tinyspeck.slackmacgap"]
        )
        let openGroup = SnippetGroup(name: "General", snippets: [snippetExcluded])
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippetExcluded,
                group: openGroup,
                scopeContext: ScopeMatchContext(bundleID: "com.tinyspeck.slackmacgap"),
                muteStore: muteStore
            ),
            .refuseOutOfScope(bundleID: "com.tinyspeck.slackmacgap")
        )
    }

    func testBundlelessProcessDowngradesResolvedModeAndRefusesDeliveryInAllowlistMode() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-bundleless-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ruleStore = AppRuleStore(fileURL: tempDir.appendingPathComponent("app-rules.json"))
        let muteStore = AppMuteStore(ruleStore: ruleStore)
        let snippet = SnippetModel(title: "Hello", triggerKeyword: ";hi", replacementText: "Hello")
        let group = SnippetGroup(name: "General", snippets: [snippet])

        // Allowlist mode: nil sourceApp / nil or blank scopeContext fails closed.
        ruleStore.setFilterMode(.onlyListed)
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .insert, sourceApp: nil, muteStore: muteStore),
            .copy
        )
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: group,
                scopeContext: nil,
                muteStore: muteStore
            ),
            .refuseMutedApp(bundleID: nil)
        )
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: group,
                scopeContext: ScopeMatchContext(bundleID: ""),
                muteStore: muteStore
            ),
            .refuseMutedApp(bundleID: "")
        )
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: group,
                scopeContext: ScopeMatchContext(bundleID: "   "),
                muteStore: muteStore
            ),
            .refuseMutedApp(bundleID: "   ")
        )

        // Denylist mode: bundleless process remains allowed.
        ruleStore.setFilterMode(.allExcept)
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .insert, sourceApp: nil, muteStore: muteStore),
            .insert
        )
        XCTAssertEqual(
            SearchExpansionDeliveryGuard.evaluate(
                snippet: snippet,
                group: group,
                scopeContext: nil,
                muteStore: muteStore
            ),
            .allow
        )
    }

    // MARK: - GroupEditorController Quick Search toggle

    @MainActor
    func testGroupEditorControllerReadsAndSavesIncludeInQuickSearchToggle() throws {
        _ = NSApplication.shared
        let existing = SnippetGroup(name: "Autocorrect", includeInQuickSearch: false)
        let controller = GroupEditorController(
            existing: existing,
            loc: .shared,
            validate: { _ in nil },
            onFinish: { _ in }
        )
        _ = controller.view
        XCTAssertFalse(controller.currentDraft.includeInQuickSearch)

        func descendants(of view: NSView) -> [NSView] {
            view.subviews + view.subviews.flatMap { descendants(of: $0) }
        }
        let label = LocalizationManager.shared.s("ax.groupeditor.includeInQuickSearch")
        let toggle = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSSwitch }.first {
                $0.accessibilityLabel() == label
            }
        )
        XCTAssertEqual(toggle.state, .off)
        toggle.state = .on
        XCTAssertTrue(controller.currentDraft.includeInQuickSearch)
    }

    // MARK: - Localization coverage for new keys

    func testQuickSearchAndScopingLocalizationKeysExistInAllLanguages() {
        let keys = [
            "groupeditor.includeInQuickSearch",
            "ax.groupeditor.includeInQuickSearch",
            "palette.section.otherApps",
            "palette.muted.badge",
            "palette.muted.tooltip",
            "palette.delivery.mutedRefused",
            "palette.delivery.outOfScopeRefused"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing key \(key) in \(language.rawValue)")
            }
        }
    }
}
