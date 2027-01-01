import Foundation
import XCTest
@testable import ExpanderEngine

final class AppRuleStoreTests: XCTestCase {

    private func makeTempDir(prefix: String = "DevTypeAppRuleStore") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Persistence & Normalization

    func testFreshInstallPersistenceAndCanonicalBundleIDNormalization() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        let store = AppRuleStore(fileURL: fileURL)

        XCTAssertEqual(store.filterMode(), .allExcept)
        XCTAssertEqual(store.globalInjectionPolicy(), .default)
        XCTAssertTrue(store.allRules().isEmpty)

        store.setFilterMode(.onlyListed)
        store.setGlobalInjectionPolicy(AppInjectionPolicy(
            backend: .clipboard,
            postPasteActions: .cursorOnly,
            forcePlainText: true
        ))
        let expansionOverride = ExpansionPolicy(
            delimiterMode: .keepDelimiter,
            delimiterSet: .whitespaceOnly
        )
        let deliveryOverride = AppInjectionPolicy(
            backend: .unicode,
            pasteShortcut: PasteShortcut(keyCode: 9, modifiers: [.control, .shift]),
            postPasteActions: .cursorAndTrailingKeys,
            forcePlainText: false
        )
        store.setRule(
            AppRule(
                enabled: true,
                expansionPolicy: expansionOverride,
                injectionPolicy: deliveryOverride
            ),
            for: "  COM.MICROSOFT.VSCODE  "
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        // Trimmed, with the typed case kept; the same ID in another case replaces the rule.
        XCTAssertEqual(store.allRules().map(\.bundleID), ["COM.MICROSOFT.VSCODE"])
        store.setRule(try XCTUnwrap(store.rule(for: "com.microsoft.VSCode")), for: "com.microsoft.VSCode")
        XCTAssertEqual(store.allRules().map(\.bundleID), ["com.microsoft.VSCode"])

        let reloaded = AppRuleStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.filterMode(), .onlyListed)
        XCTAssertEqual(reloaded.globalInjectionPolicy().backend, .clipboard)
        XCTAssertEqual(reloaded.globalInjectionPolicy().postPasteActions, .cursorOnly)
        XCTAssertEqual(reloaded.globalInjectionPolicy().forcePlainText, true)

        let rule = try XCTUnwrap(reloaded.rule(for: "com.microsoft.VSCode"))
        XCTAssertTrue(rule.enabled)
        XCTAssertEqual(rule.expansionPolicy, expansionOverride)
        XCTAssertEqual(rule.injectionPolicy, deliveryOverride)
        XCTAssertEqual(reloaded.expansionPolicy(for: "com.microsoft.VSCode"), expansionOverride)
        XCTAssertEqual(reloaded.resolvedInjectionPolicy(for: "com.microsoft.VSCode").backend, .unicode)
        XCTAssertFalse(reloaded.resolvedInjectionPolicy(for: "com.microsoft.VSCode").forcePlainText)
    }

    // MARK: - One-Time Idempotent Legacy Migration

    func testOneTimeLegacyMigrationImportsMutedAppsAndInjectionPoliciesWithoutDeletingLegacyFiles() throws {
        let dir = try makeTempDir(prefix: "DevTypeLegacyMigration")
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyMutedURL = dir.appendingPathComponent(LibraryPackage.mutedAppsFileName)
        let legacyPoliciesURL = dir.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        let appRulesURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(["com.1password.1password", "com.apple.Terminal"]).write(to: legacyMutedURL)

        let legacyPolicySnapshot = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .clipboard, postPasteActions: .cursorOnly),
            appPolicies: [
                "com.apple.terminal": AppInjectionPolicy(backend: .unicode),
                "com.utmapp.utm": AppInjectionPolicy(
                    backend: .clipboard,
                    pasteShortcut: PasteShortcut(keyCode: 9, modifiers: [.control, .shift])
                )
            ]
        )
        try AppInjectionPolicyStore.encodeSnapshot(legacyPolicySnapshot).write(to: legacyPoliciesURL)

        XCTAssertFalse(FileManager.default.fileExists(atPath: appRulesURL.path))

        let migrated = AppRuleStore(localDirectory: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: appRulesURL.path))
        // Legacy files MUST remain untouched on disk for downgrade safety.
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyMutedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyPoliciesURL.path))

        XCTAssertEqual(migrated.filterMode(), .allExcept)
        XCTAssertEqual(migrated.globalInjectionPolicy().backend, .clipboard)
        XCTAssertEqual(migrated.globalInjectionPolicy().postPasteActions, .cursorOnly)

        // Muted-only app is disabled with no delivery override.
        XCTAssertTrue(migrated.isBlocked("com.1password.1password"))
        XCTAssertNil(migrated.injectionPolicy(for: "com.1password.1password"))

        // Overlapping app preserves both disabled state and delivery override.
        XCTAssertTrue(migrated.isBlocked("com.apple.Terminal"))
        XCTAssertEqual(migrated.injectionPolicy(for: "com.apple.Terminal")?.backend, .unicode)

        // Delivery-only app remains enabled with its delivery override.
        XCTAssertFalse(migrated.isBlocked("com.utmapp.UTM"))
        XCTAssertEqual(migrated.injectionPolicy(for: "com.utmapp.UTM")?.backend, .clipboard)

        // Mutating legacy files after app-rules.json exists must NOT re-trigger migration.
        try encoder.encode(["com.example.newlyadded"]).write(to: legacyMutedURL)
        let secondLoad = AppRuleStore(localDirectory: dir)
        XCTAssertFalse(secondLoad.isBlocked("com.example.newlyadded"))
        XCTAssertTrue(secondLoad.isBlocked("com.1password.1password"))
    }

    // MARK: - Self-Exclusion & Filter Modes

    func testSelfExclusionAndFilterModesAcrossStoreAndFacades() throws {
        let dir = try makeTempDir(prefix: "DevTypeFilterModes")
        defer { try? FileManager.default.removeItem(at: dir) }

        let selfBundleID = "com.devtype.DevType"
        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { selfBundleID }
        )
        let muteFacade = AppMuteStore(ruleStore: ruleStore)
        let injectionFacade = AppInjectionPolicyStore(ruleStore: ruleStore)

        // Self bundle ID is always ignored on writes and never blocked/overridden.
        ruleStore.setRule(
            AppRule(
                enabled: false,
                expansionPolicy: ExpansionPolicy(delimiterMode: .immediate),
                injectionPolicy: AppInjectionPolicy(backend: .unicode)
            ),
            for: selfBundleID
        )
        muteFacade.mute(selfBundleID)
        injectionFacade.setPolicy(AppInjectionPolicy(backend: .unicode), for: selfBundleID)
        XCTAssertNil(ruleStore.rule(for: selfBundleID))
        XCTAssertFalse(ruleStore.isBlocked(selfBundleID))
        XCTAssertFalse(muteFacade.isMuted(selfBundleID))
        XCTAssertNil(ruleStore.expansionPolicy(for: selfBundleID))
        XCTAssertNil(injectionFacade.policy(for: selfBundleID))

        // In allExcept mode, unlisted apps are allowed; disabled apps are blocked.
        ruleStore.setFilterMode(.allExcept)
        muteFacade.mute("com.apple.Safari")
        XCTAssertTrue(ruleStore.isBlocked("com.apple.Safari"))
        XCTAssertTrue(muteFacade.isMuted("com.apple.Safari"))
        XCTAssertFalse(ruleStore.isBlocked("com.apple.Notes"))
        XCTAssertFalse(muteFacade.isMuted("com.apple.Notes"))

        // In onlyListed mode, unlisted apps are blocked; explicitly enabled apps are allowed.
        ruleStore.setFilterMode(.onlyListed)
        XCTAssertTrue(ruleStore.isBlocked("com.apple.Notes"))
        XCTAssertTrue(muteFacade.isMuted("com.apple.Notes"))
        XCTAssertTrue(ruleStore.isBlocked("com.apple.Safari"))

        ruleStore.setEnabled(true, for: "com.apple.Notes")
        XCTAssertFalse(ruleStore.isBlocked("com.apple.Notes"))
        XCTAssertFalse(muteFacade.isMuted("com.apple.Notes"))
        XCTAssertTrue(ruleStore.isExpansionAllowed(for: "com.apple.Notes"))

        // Unmuting via legacy facade in onlyListed mode enables the app.
        muteFacade.unmute("com.apple.Safari")
        XCTAssertFalse(ruleStore.isBlocked("com.apple.Safari"))

        // FrontmostContext mirrors enablement and expansion policy override cleanly.
        let policy = ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        ruleStore.setRule(AppRule(enabled: true, expansionPolicy: policy), for: "com.apple.Notes")
        let context = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Notes",
            isMuted: ruleStore.isBlocked("com.apple.Notes"),
            expansionPolicyOverride: ruleStore.expansionPolicy(for: "com.apple.Notes")
        )
        XCTAssertTrue(context.isExpansionAllowed)
        XCTAssertEqual(context.expansionPolicyOverride, policy)
    }

    func testEventTapEngineBundlelessProcessFailClosedInAllowlistAndOpenInDenylist() throws {
        let dir = try makeTempDir(prefix: "DevTypeEventTapBundleless")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let engine = EventTapEngine()

        // Denylist mode: bundleless process is unmuted on both update and refresh.
        ruleStore.setFilterMode(.allExcept)
        engine.updateFrontmostContext(bundleID: nil, processID: 4_242, ruleStore: ruleStore)
        XCTAssertFalse(engine.frontmostContext.isMuted)

        // Switching to Allowlist mode and refreshing must mute the cached bundleless context.
        ruleStore.setFilterMode(.onlyListed)
        engine.refreshAppRuleContext(from: ruleStore)
        XCTAssertTrue(engine.frontmostContext.isMuted)

        // Direct updateFrontmostContext with nil, empty, and whitespace bundle IDs in Allowlist mode.
        for bundleID in [nil, "", "   "] as [String?] {
            engine.updateFrontmostContext(bundleID: bundleID, processID: 4_243, ruleStore: ruleStore)
            XCTAssertTrue(engine.frontmostContext.isMuted)
        }

        // Switching back to Denylist mode and refreshing unmutes the cached bundleless context.
        ruleStore.setFilterMode(.allExcept)
        engine.refreshAppRuleContext(from: ruleStore)
        XCTAssertFalse(engine.frontmostContext.isMuted)
    }

    // MARK: - Per-App ExpansionPolicy Overrides in AbbreviationMatcher

    func testAbbreviationMatcherAppliesPerAppExpansionPolicyOverrides() {
        let immediateSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello",
            delimiterModeOverride: .immediate
        )
        let delimiterSnippet = SnippetModel(
            title: "Signature",
            triggerKeyword: ";sig",
            replacementText: "Best regards",
            delimiterModeOverride: .keepDelimiter
        )
        let paramSnippet = SnippetModel(
            title: "Ticket",
            triggerKeyword: "jira {id:digits}",
            replacementText: "https://jira.example/browse/{id}",
            delimiterModeOverride: .keepDelimiter,
            isParameterizedTrigger: true
        )
        let regexSnippet = SnippetModel(
            title: "Issue",
            triggerKeyword: "#([0-9]+)",
            replacementText: "ISSUE-$1",
            delimiterModeOverride: .immediate,
            isRegexTrigger: true
        )
        let group = SnippetGroup(
            name: "General",
            snippets: [immediateSnippet, delimiterSnippet, paramSnippet, regexSnippet]
        )
        let matcher = AbbreviationMatcher(
            snippets: group.snippets,
            parameterizedMatcher: ParameterizedTriggerMatcher(snippets: group.snippets)
        )

        // 1. Immediate snippet overridden to keepDelimiter + whitespaceOnly:
        //    Does NOT fire immediately or on '.', DOES fire on ' '.
        let whitespacePolicy = ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        let whitespaceContext = ScopeMatchContext(
            bundleID: "com.microsoft.VSCode",
            expansionPolicyOverride: whitespacePolicy
        )
        XCTAssertNil(matcher.match(characters: Array(";hi"), scopeContext: whitespaceContext))
        XCTAssertNil(matcher.match(characters: Array(";hi."), scopeContext: whitespaceContext))
        let spaceMatch = matcher.match(characters: Array(";hi "), scopeContext: whitespaceContext)
        XCTAssertEqual(spaceMatch?.snippet.triggerKeyword, ";hi")
        XCTAssertEqual(spaceMatch?.terminator, " ")

        // 2. Delimiter snippet overridden to immediate fires without a trailing delimiter.
        let immediateContext = ScopeMatchContext(
            bundleID: "com.apple.Notes",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .immediate)
        )
        let immediateMatch = matcher.match(characters: Array(";sig"), scopeContext: immediateContext)
        XCTAssertEqual(immediateMatch?.snippet.triggerKeyword, ";sig")
        XCTAssertEqual(immediateMatch?.terminator, "")

        // 3. Custom delimiter set override (e.g. only ';' acts as delimiter).
        let customContext = ScopeMatchContext(
            bundleID: "com.apple.Terminal",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .custom(";"))
        )
        XCTAssertNil(matcher.match(characters: Array(";sig "), scopeContext: customContext))
        let customMatch = matcher.match(characters: Array(";sig;"), scopeContext: customContext)
        XCTAssertEqual(customMatch?.snippet.triggerKeyword, ";sig")
        XCTAssertEqual(customMatch?.terminator, ";")

        // 4. Parameterized trigger respects per-app custom delimiter override.
        XCTAssertNil(matcher.match(characters: Array("jira 42 "), scopeContext: customContext))
        let paramMatch = matcher.match(characters: Array("jira 42;"), scopeContext: customContext)
        XCTAssertEqual(paramMatch?.snippet.triggerKeyword, "jira {id:digits}")
        XCTAssertEqual(paramMatch?.terminator, ";")

        // 5. Regex trigger overridden to require whitespace delimiter waits for space.
        XCTAssertNil(matcher.match(characters: Array("#123"), scopeContext: whitespaceContext))
        let regexMatch = matcher.match(characters: Array("#123 "), scopeContext: whitespaceContext)
        XCTAssertEqual(regexMatch?.snippet.triggerKeyword, "#([0-9]+)")
        XCTAssertEqual(regexMatch?.terminator, " ")
    }

    // MARK: - Keystroke Pacing Through the Rule Store (integration of #471 and #477)

    /// `AppInjectionPolicyStore.shared` is backed by `AppRuleStore.shared`, so the rule store must
    /// resolve per-app and global keystroke/backspace delays and the built-in remote-desktop presets
    /// exactly as a standalone policy store does.
    func testRuleStoreBackedResolutionKeepsKeystrokePacingAndMatchesStandaloneStore() throws {
        let dir = try makeTempDir(prefix: "DevTypeRuleStorePacing")
        defer { try? FileManager.default.removeItem(at: dir) }

        let remoteID = "com.microsoft.rdc.macos"
        let preset = try XCTUnwrap(AppInjectionPolicyStore.builtInPacingPreset(for: remoteID))
        XCTAssertGreaterThan(preset.keystrokeDelayMs, 0)

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let facade = AppInjectionPolicyStore(ruleStore: ruleStore)
        let standalone = AppInjectionPolicyStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        )

        let global = AppInjectionPolicy(backend: .auto, keystrokeDelayMs: 3, backspaceDelayMs: 4)
        let paced = AppInjectionPolicy(backend: .unicode, keystrokeDelayMs: 7, backspaceDelayMs: 9)
        let unpacedRemote = AppInjectionPolicy(backend: .clipboard, keystrokeDelayMs: 0, backspaceDelayMs: 0)
        ruleStore.setGlobalInjectionPolicy(global)
        ruleStore.setInjectionPolicy(paced, for: "com.example.Paced")
        standalone.setGlobalPolicy(global)
        standalone.setPolicy(paced, for: "com.example.Paced")

        // Per-app delays win.
        XCTAssertEqual(facade.resolvedPolicy(for: "com.example.Paced").keystrokeDelayMs, 7)
        XCTAssertEqual(facade.resolvedPolicy(for: "com.example.Paced").backspaceDelayMs, 9)
        // A remote-desktop client with no rule gets its built-in preset ahead of the global default.
        XCTAssertEqual(facade.resolvedPolicy(for: remoteID).keystrokeDelayMs, preset.keystrokeDelayMs)
        XCTAssertEqual(facade.resolvedPolicy(for: remoteID).backspaceDelayMs, preset.backspaceDelayMs)
        // Any other app falls back to the global default.
        XCTAssertEqual(facade.resolvedPolicy(for: "com.example.Local").keystrokeDelayMs, 3)
        XCTAssertEqual(facade.resolvedPolicy(for: "com.example.Local").backspaceDelayMs, 4)

        for bundleID in ["com.example.Paced", remoteID, "com.example.Local"] {
            XCTAssertEqual(
                facade.resolvedPolicy(for: bundleID),
                standalone.resolvedPolicy(for: bundleID),
                "rule-store-backed resolution must match the standalone store for \(bundleID)"
            )
        }

        // An explicit 0 ms on the remote client opts out of its preset.
        ruleStore.setInjectionPolicy(unpacedRemote, for: remoteID)
        standalone.setPolicy(unpacedRemote, for: remoteID)
        XCTAssertEqual(facade.resolvedPolicy(for: remoteID).keystrokeDelayMs, 0)
        XCTAssertEqual(facade.resolvedPolicy(for: remoteID).backspaceDelayMs, 0)
        XCTAssertEqual(facade.resolvedPolicy(for: remoteID), standalone.resolvedPolicy(for: remoteID))
    }

    func testLegacyMigrationCarriesKeystrokePacingIntoAppRulesAndAcrossReload() throws {
        let dir = try makeTempDir(prefix: "DevTypeRuleStorePacingMigration")
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyPolicySnapshot = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .auto, keystrokeDelayMs: 2, backspaceDelayMs: 5),
            appPolicies: [
                "com.example.paced": AppInjectionPolicy(backend: .unicode, keystrokeDelayMs: 11, backspaceDelayMs: 13)
            ]
        )
        try AppInjectionPolicyStore.encodeSnapshot(legacyPolicySnapshot)
            .write(to: dir.appendingPathComponent(LibraryPackage.injectionPoliciesFileName))

        let migrated = AppRuleStore(localDirectory: dir)
        XCTAssertEqual(migrated.injectionPolicy(for: "com.example.paced")?.keystrokeDelayMs, 11)
        XCTAssertEqual(migrated.resolvedInjectionPolicy(for: "com.example.paced").keystrokeDelayMs, 11)
        XCTAssertEqual(migrated.resolvedInjectionPolicy(for: "com.example.paced").backspaceDelayMs, 13)
        XCTAssertEqual(migrated.resolvedInjectionPolicy(for: "com.example.other").keystrokeDelayMs, 2)

        let reloaded = AppRuleStore(localDirectory: dir)
        XCTAssertEqual(reloaded.resolvedInjectionPolicy(for: "com.example.paced").keystrokeDelayMs, 11)
        XCTAssertEqual(reloaded.resolvedInjectionPolicy(for: "com.example.paced").backspaceDelayMs, 13)
        XCTAssertEqual(reloaded.resolvedInjectionPolicy(for: "com.example.other").backspaceDelayMs, 5)
    }

    // MARK: - Package Export & Import Round-Trip

    func testDevTypePackageAndZipRoundTripAppRulesAndLegacyFallback() throws {
        let dir = try makeTempDir(prefix: "DevTypeAppRulesPackage")
        defer { try? FileManager.default.removeItem(at: dir) }

        let group = SnippetGroup(
            name: "Work",
            snippets: [SnippetModel(title: "Mail", triggerKeyword: ";m", replacementText: "a@b.com")]
        )
        let snapshot = AppRuleSnapshot(
            filterMode: .onlyListed,
            globalInjectionPolicy: AppInjectionPolicy(backend: .clipboard, forcePlainText: true),
            rules: [
                "com.apple.notes": AppRule(
                    enabled: true,
                    expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
                    injectionPolicy: AppInjectionPolicy(backend: .unicode)
                ),
                "com.1password.1password": AppRule(enabled: false)
            ]
        )

        // .devtype package directory round-trip
        let packageURL = dir.appendingPathComponent("Export.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: [group],
            to: packageURL,
            appRules: snapshot
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: LibraryPackage.appRulesFileURL(in: packageURL).path))

        let dirPlan = try SnippetImporter.prepareImport(from: packageURL)
        XCTAssertTrue(dirPlan.hasAppRulesSidecar)
        XCTAssertEqual(dirPlan.appRules, snapshot)
        XCTAssertFalse(dirPlan.restoreAppRules)

        // .devtype.zip round-trip
        let zipURL = dir.appendingPathComponent("Export.devtype.zip")
        let zipData = try SnippetExporter.devTypePackageZipData(
            from: [group],
            appRules: snapshot
        )
        try zipData.write(to: zipURL)

        let zipPlan = try SnippetImporter.prepareImport(from: zipURL)
        XCTAssertTrue(zipPlan.hasAppRulesSidecar)
        XCTAssertEqual(zipPlan.appRules, snapshot)

        // Unreadable app-rules.json emits .appRulesUnreadable note rather than silently ignoring it.
        let corruptPackageURL = dir.appendingPathComponent("Corrupt.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(from: [group], to: corruptPackageURL)
        try Data("{not valid json".utf8).write(to: LibraryPackage.appRulesFileURL(in: corruptPackageURL))
        let corruptPlan = try SnippetImporter.prepareImport(from: corruptPackageURL)
        XCTAssertFalse(corruptPlan.hasAppRulesSidecar)
        XCTAssertTrue(corruptPlan.notes.contains(.appRulesUnreadable))
    }

    // MARK: - AI Egress Policy & Backward Compatibility

    func testLegacyAppRulesJSONWithoutAIEgressPolicyDecodesCleanly() throws {
        let dir = try makeTempDir(prefix: "DevTypeLegacyEgress")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        let legacyJSON = """
        {
          "version": 1,
          "filterMode": "allExcept",
          "globalInjectionPolicy": {
            "backend": "auto"
          },
          "rules": {
            "com.apple.notes": {
              "enabled": true
            }
          }
        }
        """
        try Data(legacyJSON.utf8).write(to: fileURL)

        let store = AppRuleStore(fileURL: fileURL)
        let rule = try XCTUnwrap(store.rule(for: "com.apple.Notes"))
        XCTAssertTrue(rule.enabled)
        XCTAssertNil(rule.aiEgressPolicy)
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.apple.Notes"), .allowCloud)
    }

    func testDefaultLocalOnlyAppsAndDomainsAndExplicitOverrides() throws {
        let dir = try makeTempDir(prefix: "DevTypeEgressPolicy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        let store = AppRuleStore(fileURL: fileURL)

        // Fresh store remains empty in allRules() while built-in defaults resolve to .localOnly.
        XCTAssertTrue(store.allRules().isEmpty)
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.1password.1password"), .localOnly)
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.apple.Terminal"), .localOnly)
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.googlecode.iterm2"), .localOnly)
        XCTAssertEqual(
            store.resolvedAIEgressPolicy(for: "com.apple.Safari", pageHost: "online.chase.com"),
            .localOnly
        )
        XCTAssertEqual(
            store.resolvedAIEgressPolicy(for: "com.apple.Safari", pageHost: "portal.mychart.org"),
            .localOnly
        )
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.apple.Notes"), .allowCloud)

        // Explicit override persists and is preserved across unrelated mutations.
        store.setAIEgressPolicy(.blockAI, for: "com.apple.Terminal")
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.apple.Terminal"), .blockAI)

        store.setEnabled(false, for: "com.apple.Terminal")
        XCTAssertEqual(store.aiEgressPolicy(for: "com.apple.Terminal"), .blockAI)

        let reloaded = AppRuleStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.aiEgressPolicy(for: "com.apple.Terminal"), .blockAI)
        XCTAssertEqual(reloaded.resolvedAIEgressPolicy(for: "com.apple.Terminal"), .blockAI)
    }

    // MARK: - Field preservation and unreadable files

    /// Every single-field setter must leave the other fields alone. `aiEgressPolicy` matters most:
    /// losing it would let text from an app the user blocked reach a cloud provider.
    func testEverySingleFieldSetterPreservesAllOtherRuleFields() throws {
        let app = "com.example.guarded"
        let full = AppRule(
            enabled: false,
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
            injectionPolicy: AppInjectionPolicy(backend: .clipboard),
            aiIntentProfile: .email,
            aiActionOrderOverride: [.proofread, .formal],
            styleLearningPolicy: .mute,
            styleToneHint: "formal",
            aiEgressPolicy: .blockAI
        )
        let mutations: [(name: String, apply: (AppRuleStore) -> Void, expect: (inout AppRule) -> Void)] = [
            ("enabled", { $0.setEnabled(true, for: app) }, { $0.enabled = true }),
            ("egress", { $0.setAIEgressPolicy(.localOnly, for: app) }, { $0.aiEgressPolicy = .localOnly }),
            ("injection", { $0.setInjectionPolicy(AppInjectionPolicy(backend: .unicode), for: app) },
             { $0.injectionPolicy = AppInjectionPolicy(backend: .unicode).sanitized() }),
            ("removeInjection", { $0.removeInjectionPolicy(for: app) }, { $0.injectionPolicy = nil }),
            ("style", { $0.setStylePreferences(learningPolicy: .pause, toneHint: "casual", for: app) }, {
                $0.styleLearningPolicy = .pause
                $0.styleToneHint = "casual"
            }),
            ("intent", { $0.setAIIntentProfile(.workChat, for: app) }, { $0.aiIntentProfile = .workChat }),
            ("order", { $0.setAIActionOrderOverride([.formal], for: app) }, { $0.aiActionOrderOverride = [.formal] }),
            ("replaceMuted", { $0.replaceMutedApps([]) }, { $0.enabled = true }),
            ("mergeMuted", { _ = $0.mergeMutedApps([app]) }, { _ in })
        ]
        for mutation in mutations {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
            store.setRule(full, for: app)
            var expected = full
            mutation.expect(&expected)
            mutation.apply(store)
            XCTAssertEqual(store.rule(for: app), expected, mutation.name)
        }
    }

    func testUnknownPolicyValuesKeepTheRuleAndResolveToTheStrictestChoice() throws {
        let json = """
        {"version": 1, "filterMode": "allExcept", "rules": {
          "com.example.future": {"enabled": false, "aiEgressPolicy": "someFuturePolicy",
            "styleLearningPolicy": "someFuturePolicy", "aiIntentProfile": "someFutureProfile",
            "aiActionOrderOverride": ["proofread", "someFutureAction"]},
          "com.example.blocked": {"aiEgressPolicy": "blockAI"}}}
        """
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        try Data(json.utf8).write(to: fileURL)

        let store = AppRuleStore(fileURL: fileURL)
        let future = try XCTUnwrap(store.rule(for: "com.example.future"))
        XCTAssertFalse(future.enabled)
        XCTAssertEqual(future.aiEgressPolicy, .blockAI)
        XCTAssertEqual(future.styleLearningPolicy, .mute)
        XCTAssertNil(future.aiIntentProfile)
        XCTAssertEqual(future.aiActionOrderOverride, [.proofread])
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.example.blocked"), .blockAI)
    }

    func testUndecodableAppRulesFileIsPreservedBeforeTheNextSave() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        let original = Data(#"{"version": 1, "rules": ["not", "a", "dictionary"]}"#.utf8)
        try original.write(to: fileURL)

        let store = AppRuleStore(fileURL: fileURL)
        store.setEnabled(false, for: "com.example.muted")

        XCTAssertEqual(try Data(contentsOf: fileURL.appendingPathExtension("unreadable")), original)
        XCTAssertTrue(AppRuleStore(fileURL: fileURL).isBlocked("com.example.muted"))
    }

    func testReloadOfAnUndecodableFileKeepsTheRulesInMemoryAndPreservesTheFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        let store = AppRuleStore(fileURL: fileURL)
        store.setAIEgressPolicy(.blockAI, for: "com.example.blocked")
        let damaged = Data("{ truncated".utf8)
        try damaged.write(to: fileURL)

        store.reloadFromDisk()
        XCTAssertEqual(store.resolvedAIEgressPolicy(for: "com.example.blocked"), .blockAI)
        store.setEnabled(false, for: "com.example.muted")
        XCTAssertEqual(try Data(contentsOf: fileURL.appendingPathExtension("unreadable")), damaged)
        XCTAssertEqual(AppRuleStore(fileURL: fileURL).resolvedAIEgressPolicy(for: "com.example.blocked"), .blockAI)
    }
}
