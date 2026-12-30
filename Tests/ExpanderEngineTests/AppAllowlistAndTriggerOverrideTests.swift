import XCTest
@testable import ExpanderEngine

final class AppAllowlistAndTriggerOverrideTests: XCTestCase {

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - AppMuteStore Allowlist Mode & Legacy Compatibility

    func testAppMuteStoreDecodesLegacyArrayAsDenylist() throws {
        let dir = try makeTempDirectory(prefix: "DevTypeMuteLegacy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("muted-apps.json")
        let legacyJSON = Data("""
        ["com.apple.Terminal", "com.googlecode.iterm2"]
        """.utf8)
        try legacyJSON.write(to: url, options: .atomic)

        let store = AppMuteStore(fileURL: url)
        XCTAssertEqual(store.mode, .denylist)
        XCTAssertEqual(store.allMuted(), ["com.apple.Terminal", "com.googlecode.iterm2"])
        XCTAssertTrue(store.isMuted("com.apple.Terminal"))
        XCTAssertFalse(store.isMuted("com.apple.Notes"))
    }

    func testAppMuteStoreWritesPlainArrayInDenylistAndStructuredJSONInAllowlist() throws {
        let denylistSnapshot = AppMuteSnapshot(
            mode: .denylist,
            bundleIDs: ["com.apple.Terminal", "com.apple.Terminal", "  ", "com.apple.Notes"]
        )
        let denylistData = try AppMuteStore.encodeSnapshot(denylistSnapshot)
        let decodedLegacyArray = try JSONDecoder().decode([String].self, from: denylistData)
        XCTAssertEqual(decodedLegacyArray, ["com.apple.Notes", "com.apple.Terminal"])

        let allowlistSnapshot = AppMuteSnapshot(
            mode: .allowlist,
            bundleIDs: ["com.microsoft.VSCode", "com.apple.TextEdit"]
        )
        let allowlistData = try AppMuteStore.encodeSnapshot(allowlistSnapshot)
        XCTAssertNil(try? JSONDecoder().decode([String].self, from: allowlistData))

        let decodedAllowlist = try AppMuteStore.decodeSnapshot(from: allowlistData)
        XCTAssertEqual(decodedAllowlist.mode, .allowlist)
        XCTAssertEqual(decodedAllowlist.bundleIDs, ["com.apple.TextEdit", "com.microsoft.VSCode"])
    }

    func testAppMuteStoreAllowlistEvaluationAndSelfExclusion() throws {
        let dir = try makeTempDirectory(prefix: "DevTypeMuteAllowlist")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("muted-apps.json")
        let store = AppMuteStore(fileURL: url)
        store.setMode(.allowlist)
        store.addListed("com.microsoft.VSCode")

        XCTAssertEqual(store.mode, .allowlist)
        XCTAssertFalse(store.isMuted("com.microsoft.VSCode"))
        XCTAssertFalse(store.isMuted("COM.MICROSOFT.VSCODE"))
        XCTAssertTrue(store.isMuted("com.apple.Safari"))
        XCTAssertTrue(store.isMuted(nil))

        // DevType itself must never be muted, even in allowlist mode.
        if let selfID = Bundle.main.bundleIdentifier, !selfID.isEmpty {
            XCTAssertFalse(store.isMuted(selfID))
        }

        // Wait for async persistence and reload from disk.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url),
               let snapshot = try? AppMuteStore.decodeSnapshot(from: data),
               snapshot.mode == .allowlist,
               snapshot.bundleIDs == ["com.microsoft.VSCode"] {
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        let reloaded = AppMuteStore(fileURL: url)
        XCTAssertEqual(reloaded.mode, .allowlist)
        XCTAssertFalse(reloaded.isMuted("com.microsoft.VSCode"))
        XCTAssertTrue(reloaded.isMuted("com.apple.Safari"))
    }

    func testAppMuteStoreModeAwareMuteAndUnmuteHelpers() throws {
        let dir = try makeTempDirectory(prefix: "DevTypeMuteToggle")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppMuteStore(fileURL: dir.appendingPathComponent("muted-apps.json"))
        store.setMode(.allowlist)

        // Initially unlisted => muted in allowlist mode.
        XCTAssertTrue(store.isMuted("com.apple.TextEdit"))
        // unmute(_:) adds to allowlist => no longer muted.
        store.unmute("com.apple.TextEdit")
        XCTAssertFalse(store.isMuted("com.apple.TextEdit"))
        XCTAssertTrue(store.isListed("com.apple.TextEdit"))
        // mute(_:) removes from allowlist => muted again.
        store.mute("com.apple.TextEdit")
        XCTAssertTrue(store.isMuted("com.apple.TextEdit"))
        XCTAssertFalse(store.isListed("com.apple.TextEdit"))
    }

    func testAppRuleStoreAndAppMuteStoreOptionalAndWhitespaceBundleIDGating() throws {
        let dir = try makeTempDirectory(prefix: "DevTypeOptionalBundleGating")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))
        ruleStore.selfBundleIdentifierProvider = { "com.devtype.self" }
        let backedMuteStore = AppMuteStore(ruleStore: ruleStore)

        let standaloneMuteStore = AppMuteStore(fileURL: dir.appendingPathComponent("muted-apps.json"))
        standaloneMuteStore.selfBundleIdentifierProvider = { "com.devtype.self" }

        let bundlelessInputs: [String?] = [nil, "", "   ", "\n\t "]

        // Denylist mode (.allExcept / .denylist): bundleless processes remain unmuted.
        ruleStore.setFilterMode(.allExcept)
        standaloneMuteStore.setMode(.denylist)
        for input in bundlelessInputs {
            XCTAssertFalse(ruleStore.isBlocked(input))
            XCTAssertTrue(ruleStore.isExpansionAllowed(for: input))
            XCTAssertFalse(backedMuteStore.isMuted(input))
            XCTAssertFalse(standaloneMuteStore.isMuted(input))
        }
        XCTAssertFalse(ruleStore.isBlocked("com.devtype.self"))
        XCTAssertFalse(backedMuteStore.isMuted("com.devtype.self"))
        XCTAssertFalse(standaloneMuteStore.isMuted("com.devtype.self"))

        // Allowlist mode (.onlyListed / .allowlist): bundleless processes fail closed.
        ruleStore.setFilterMode(.onlyListed)
        ruleStore.setEnabled(true, for: "com.microsoft.VSCode")
        standaloneMuteStore.setMode(.allowlist)
        standaloneMuteStore.addListed("com.microsoft.VSCode")

        for input in bundlelessInputs {
            XCTAssertTrue(ruleStore.isBlocked(input))
            XCTAssertFalse(ruleStore.isExpansionAllowed(for: input))
            XCTAssertTrue(backedMuteStore.isMuted(input))
            XCTAssertTrue(standaloneMuteStore.isMuted(input))
        }

        // Allowlisted app and DevType itself remain unmuted in allowlist mode.
        XCTAssertFalse(ruleStore.isBlocked("  com.microsoft.VSCode  "))
        XCTAssertTrue(ruleStore.isExpansionAllowed(for: "  com.microsoft.VSCode  "))
        XCTAssertFalse(backedMuteStore.isMuted("  com.microsoft.VSCode  "))
        XCTAssertFalse(standaloneMuteStore.isMuted("  com.microsoft.VSCode  "))
        XCTAssertFalse(ruleStore.isBlocked("com.devtype.self"))
        XCTAssertFalse(ruleStore.isBlocked("  com.devtype.self  "))
        XCTAssertFalse(backedMuteStore.isMuted("com.devtype.self"))
        XCTAssertFalse(standaloneMuteStore.isMuted("com.devtype.self"))
        XCTAssertFalse(standaloneMuteStore.isMuted("  com.devtype.self  "))
    }

    // MARK: - AppInjectionPolicyStore ExpansionPolicy Persistence (Schema v1)

    func testAppInjectionPolicyStorePersistsExpansionPolicyWithSchemaVersion1() throws {
        let dir = try makeTempDirectory(prefix: "DevTypePolicyExpansion")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("injection-policies.json")
        let store = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(AppInjectionPolicyStore.persistenceSchemaVersion, 1)

        let terminalPolicy = ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, pasteShortcut: nil, expansionPolicy: terminalPolicy),
            for: "com.apple.Terminal"
        )

        let rawData = try Data(contentsOf: url)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        XCTAssertEqual(jsonObject["version"] as? Int, 1)

        let reloaded = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(reloaded.policy(for: "com.apple.Terminal")?.expansionPolicy, terminalPolicy)
        XCTAssertEqual(reloaded.resolvedPolicy(for: "com.apple.Terminal").expansionPolicy, terminalPolicy)
        XCTAssertNil(reloaded.resolvedPolicy(for: "com.apple.TextEdit").expansionPolicy)
    }

    func testAppInjectionPolicyStoreDecodesLegacyV1WithoutExpansionPolicy() throws {
        let dir = try makeTempDirectory(prefix: "DevTypePolicyLegacyV1")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("injection-policies.json")
        let legacyJSON = Data("""
        {
          "version": 1,
          "globalPolicy": {
            "backend": "auto"
          },
          "appPolicies": {
            "com.apple.Terminal": {
              "backend": "unicode"
            }
          }
        }
        """.utf8)
        try legacyJSON.write(to: url, options: .atomic)

        let store = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(store.policy(for: "com.apple.Terminal")?.backend, .unicode)
        XCTAssertNil(store.policy(for: "com.apple.Terminal")?.expansionPolicy)
        XCTAssertNil(store.resolvedPolicy(for: "com.apple.Terminal").expansionPolicy)
    }

    // MARK: - Matcher Per-App ExpansionPolicy Precedence

    func testAbbreviationMatcherPerAppExpansionPolicyPrecedenceLiteral() {
        let immediateSnippet = SnippetModel(
            title: "API",
            triggerKeyword: ":api",
            replacementText: "https://api.example.com",
            requireWordBoundary: false,
            delimiterModeOverride: .immediate
        )
        let delimiterSnippet = SnippetModel(
            title: "Word",
            triggerKeyword: "brb",
            replacementText: "be right back",
            requireWordBoundary: true,
            delimiterModeOverride: .keepDelimiter
        )
        let group = SnippetGroup(
            name: "General",
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .allNonWord),
            snippets: [immediateSnippet, delimiterSnippet]
        )
        let matcher = AbbreviationMatcher(snippets: SnippetStore.expandableSnippets(in: [group]))

        // Without override: :api fires immediately; brb waits for delimiter.
        XCTAssertEqual(matcher.match(characters: Array(":api"))?.snippet.triggerKeyword, ":api")
        XCTAssertNil(matcher.match(characters: Array("brb")))

        // Override forces keepDelimiter + whitespaceOnly on :api.
        let terminalContext = ScopeMatchContext(
            bundleID: "com.apple.Terminal",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        )
        XCTAssertNil(matcher.match(characters: Array(":api"), scopeContext: terminalContext))
        XCTAssertNil(matcher.match(characters: Array(":api."), scopeContext: terminalContext))
        let spaceMatch = matcher.match(characters: Array(":api "), scopeContext: terminalContext)
        XCTAssertEqual(spaceMatch?.snippet.triggerKeyword, ":api")
        XCTAssertEqual(spaceMatch?.terminator, " ")
        XCTAssertEqual(spaceMatch?.effectiveDelimiterMode, .keepDelimiter)

        // Override forces custom delimiter set on :api.
        let customContext = ScopeMatchContext(
            bundleID: "com.apple.Terminal",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .custom(";"))
        )
        XCTAssertNil(matcher.match(characters: Array(":api "), scopeContext: customContext))
        let semiMatch = matcher.match(characters: Array(":api;"), scopeContext: customContext)
        XCTAssertEqual(semiMatch?.snippet.triggerKeyword, ":api")
        XCTAssertEqual(semiMatch?.terminator, ";")
        XCTAssertEqual(semiMatch?.effectiveDelimiterMode, .abandonDelimiter)

        // Override forces immediate on brb (which otherwise requires a delimiter).
        let immediateContext = ScopeMatchContext(
            bundleID: "com.apple.Notes",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .immediate, delimiterSet: .allNonWord)
        )
        let brbImmediate = matcher.match(characters: Array("brb"), scopeContext: immediateContext)
        XCTAssertEqual(brbImmediate?.snippet.triggerKeyword, "brb")
        XCTAssertEqual(brbImmediate?.terminator, "")
        XCTAssertEqual(brbImmediate?.effectiveDelimiterMode, .immediate)
    }

    func testParameterizedTriggerMatcherPerAppExpansionPolicyOverride() {
        let snippet = SnippetModel(
            title: "PR Link",
            triggerKeyword: ":pr{num:digits}",
            replacementText: "PR #{{num}}",
            isParameterizedTrigger: true
        )
        let group = SnippetGroup(name: "Params", snippets: [snippet])
        let matcher = ParameterizedTriggerMatcher(snippets: SnippetStore.expandableSnippets(in: [group]))

        // Without override: .allNonWord allows "." as delimiter with default .keepDelimiter mode.
        let dotDefault = matcher.match(characters: Array(":pr42."))
        XCTAssertEqual(dotDefault?.terminator, ".")
        XCTAssertEqual(dotDefault?.effectiveDelimiterMode, .keepDelimiter)
        XCTAssertEqual(dotDefault?.captures["num"], "42")

        // With abandonDelimiter + whitespaceOnly override: "." no longer triggers, space does.
        let whitespaceContext = ScopeMatchContext(
            bundleID: "com.apple.Terminal",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .whitespaceOnly)
        )
        XCTAssertNil(matcher.match(characters: Array(":pr42."), scopeContext: whitespaceContext))
        let spaceMatch = matcher.match(characters: Array(":pr42 "), scopeContext: whitespaceContext)
        XCTAssertEqual(spaceMatch?.terminator, " ")
        XCTAssertEqual(spaceMatch?.effectiveDelimiterMode, .abandonDelimiter)
        XCTAssertEqual(spaceMatch?.captures["num"], "42")

        // With keepDelimiter + custom(";") override: space does not trigger, ";" does.
        let customContext = ScopeMatchContext(
            bundleID: "com.apple.Terminal",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .custom(";"))
        )
        XCTAssertNil(matcher.match(characters: Array(":pr42 "), scopeContext: customContext))
        let semiMatch = matcher.match(characters: Array(":pr42;"), scopeContext: customContext)
        XCTAssertEqual(semiMatch?.terminator, ";")
        XCTAssertEqual(semiMatch?.effectiveDelimiterMode, .keepDelimiter)
        XCTAssertEqual(semiMatch?.captures["num"], "42")
    }

    func testRegexTriggerPerAppExpansionPolicyOverride() {
        let snippet = SnippetModel(
            title: "Ticket",
            triggerKeyword: "JIRA-(?<id>\\d+)",
            replacementText: "https://jira.example.com/browse/JIRA-{{id}}",
            requireWordBoundary: false,
            delimiterModeOverride: .immediate,
            isRegexTrigger: true
        )
        let group = SnippetGroup(name: "Regex", snippets: [snippet])
        let matcher = AbbreviationMatcher(snippets: SnippetStore.expandableSnippets(in: [group]))

        // Without override: matches immediately.
        XCTAssertNotNil(matcher.match(characters: Array("JIRA-123")))

        // With abandonDelimiter + whitespaceOnly override: requires whitespace terminator.
        let overrideContext = ScopeMatchContext(
            bundleID: "com.apple.Terminal",
            expansionPolicyOverride: ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .whitespaceOnly)
        )
        XCTAssertNil(matcher.match(characters: Array("JIRA-123"), scopeContext: overrideContext))
        XCTAssertNil(matcher.match(characters: Array("JIRA-123."), scopeContext: overrideContext))
        let spaceMatch = matcher.match(characters: Array("JIRA-123 "), scopeContext: overrideContext)
        XCTAssertEqual(spaceMatch?.terminator, " ")
        XCTAssertEqual(spaceMatch?.effectiveDelimiterMode, .abandonDelimiter)
        XCTAssertEqual(spaceMatch?.captures["id"], "123")
    }

    // MARK: - .devtype & .devtype.zip Package Round-Trip

    func testDevTypePackageAndZipRoundTripAllowlistAndPerAppExpansionPolicy() throws {
        let dir = try makeTempDirectory(prefix: "DevTypePackageRoundTrip")
        defer { try? FileManager.default.removeItem(at: dir) }

        let group = SnippetGroup(
            name: "Work",
            snippets: [
                SnippetModel(title: "Hello", triggerKeyword: ";hi", replacementText: "Hello!")
            ]
        )
        let triggerOverride = ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .custom(",;"))
        let policySnapshot = AppInjectionPolicySnapshot(
            globalPolicy: .default,
            appPolicies: [
                "com.apple.Terminal": AppInjectionPolicy(
                    backend: .unicode,
                    pasteShortcut: nil,
                    expansionPolicy: triggerOverride
                )
            ]
        )

        // Directory .devtype package round-trip
        let packageURL = dir.appendingPathComponent("Export.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: [group],
            to: packageURL,
            mutedApps: ["com.microsoft.VSCode", "com.apple.TextEdit"],
            mutedAppsFilterMode: .allowlist,
            injectionPolicies: policySnapshot
        )
        let importedDir = try DevTypeJSONImporter.importPackage(packageURL)
        XCTAssertEqual(importedDir.mutedAppsFilterMode, .allowlist)
        XCTAssertEqual(importedDir.mutedApps, ["com.apple.TextEdit", "com.microsoft.VSCode"])
        XCTAssertEqual(
            importedDir.injectionPolicies?.appPolicies["com.apple.Terminal"]?.expansionPolicy,
            triggerOverride
        )

        // Archive .devtype.zip round-trip
        let zipURL = dir.appendingPathComponent("Export.devtype.zip")
        let zipData = try SnippetExporter.devTypePackageZipData(
            from: [group],
            mutedApps: ["com.microsoft.VSCode"],
            mutedAppsFilterMode: .allowlist,
            injectionPolicies: policySnapshot
        )
        try zipData.write(to: zipURL, options: .atomic)
        let importedZip = try DevTypeJSONImporter.importPackageZip(zipURL)
        XCTAssertEqual(importedZip.mutedAppsFilterMode, .allowlist)
        XCTAssertEqual(importedZip.mutedApps, ["com.microsoft.VSCode"])
        XCTAssertEqual(
            importedZip.injectionPolicies?.appPolicies["com.apple.Terminal"]?.expansionPolicy,
            triggerOverride
        )
    }
}
