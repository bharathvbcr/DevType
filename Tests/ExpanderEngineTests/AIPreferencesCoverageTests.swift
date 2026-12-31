import XCTest
@testable import ExpanderEngine

final class AIPreferencesCoverageTests: XCTestCase {
    // MARK: - AIPreferences

    func testAIPreferencesIsEnabledDefaultsOnAndTypedTriggersDefaultsOff() {
        let savedEnabled = UserDefaults.standard.object(forKey: AIPreferences.enabledKey)
        let savedTypedTriggers = UserDefaults.standard.object(forKey: AIPreferences.typedTriggersEnabledKey)
        defer {
            if let savedEnabled {
                UserDefaults.standard.set(savedEnabled, forKey: AIPreferences.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AIPreferences.enabledKey)
            }
            if let savedTypedTriggers {
                UserDefaults.standard.set(savedTypedTriggers, forKey: AIPreferences.typedTriggersEnabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AIPreferences.typedTriggersEnabledKey)
            }
            SelectionMonitor.shared.syncWithPreferences()
        }

        UserDefaults.standard.removeObject(forKey: AIPreferences.enabledKey)
        UserDefaults.standard.removeObject(forKey: AIPreferences.typedTriggersEnabledKey)

        XCTAssertTrue(AIPreferences.isEnabled)
        XCTAssertFalse(AIPreferences.isTypedTriggersEnabled)

        AIPreferences.isEnabled = false
        XCTAssertFalse(AIPreferences.isEnabled)
        AIPreferences.isEnabled = true
        XCTAssertTrue(AIPreferences.isEnabled)

        AIPreferences.isTypedTriggersEnabled = true
        XCTAssertTrue(AIPreferences.isTypedTriggersEnabled)
        AIPreferences.isTypedTriggersEnabled = false
        XCTAssertFalse(AIPreferences.isTypedTriggersEnabled)
    }

    func testSecondaryAIConsumersRemainInactiveOnFreshDefaults() async {
        let savedEnabled = UserDefaults.standard.object(forKey: AIPreferences.enabledKey)
        let savedTagSuggestions = UserDefaults.standard.object(forKey: SnippetTagSuggester.enabledKey)
        let savedSemanticRouting = UserDefaults.standard.object(forKey: AIPreferences.semanticRoutingEnabledKey)
        let savedProofread = UserDefaults.standard.object(forKey: VoicePreferences.proofreadBeforeInsertKey)
        defer {
            if let savedEnabled {
                UserDefaults.standard.set(savedEnabled, forKey: AIPreferences.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AIPreferences.enabledKey)
            }
            if let savedTagSuggestions {
                UserDefaults.standard.set(savedTagSuggestions, forKey: SnippetTagSuggester.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SnippetTagSuggester.enabledKey)
            }
            if let savedSemanticRouting {
                UserDefaults.standard.set(savedSemanticRouting, forKey: AIPreferences.semanticRoutingEnabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AIPreferences.semanticRoutingEnabledKey)
            }
            if let savedProofread {
                UserDefaults.standard.set(savedProofread, forKey: VoicePreferences.proofreadBeforeInsertKey)
            } else {
                UserDefaults.standard.removeObject(forKey: VoicePreferences.proofreadBeforeInsertKey)
            }
            SelectionMonitor.shared.syncWithPreferences()
        }

        UserDefaults.standard.removeObject(forKey: AIPreferences.enabledKey)
        UserDefaults.standard.removeObject(forKey: SnippetTagSuggester.enabledKey)
        UserDefaults.standard.removeObject(forKey: AIPreferences.semanticRoutingEnabledKey)
        UserDefaults.standard.removeObject(forKey: VoicePreferences.proofreadBeforeInsertKey)

        XCTAssertTrue(AIPreferences.isEnabled)
        XCTAssertFalse(SnippetTagSuggester.isActive)
        XCTAssertFalse(PaletteToolRouter.shouldAttemptRouting(query: "valid query"))
        let readiness = await AITransformCorrector(kind: .proofread).probe()
        XCTAssertEqual(readiness, .requiresConfiguration(.disabledInSettings))

        // The AI master switch off reports the same setting reason, not a missing download.
        VoicePreferences.isProofreadBeforeInsertEnabled = true
        AIPreferences.isEnabled = false
        let disabledReadiness = await AITransformCorrector(kind: .proofread).probe()
        XCTAssertEqual(disabledReadiness, .requiresConfiguration(.disabledInSettings))
    }

    func testTypedTriggersMigrationKeepsPassiveCachingForExplicitlyEnabledUpgrades() throws {
        let suite = "AIPreferencesCoverageTests.typedTriggersMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Upgrade from a build where devtype.ai.enabled = true also ran passive caching.
        defaults.set(true, forKey: AIPreferences.enabledKey)
        XCTAssertTrue(AIPreferences.migrateTypedTriggersOptInIfNeeded(defaults: defaults))
        XCTAssertEqual(defaults.object(forKey: AIPreferences.typedTriggersEnabledKey) as? Bool, true)
        XCTAssertTrue(SelectionMonitor(defaults: defaults).isFeatureEnabled)
        // Runs once: a later explicit opt-out survives the next launch.
        defaults.set(false, forKey: AIPreferences.typedTriggersEnabledKey)
        XCTAssertFalse(AIPreferences.migrateTypedTriggersOptInIfNeeded(defaults: defaults))
        XCTAssertEqual(defaults.object(forKey: AIPreferences.typedTriggersEnabledKey) as? Bool, false)
    }

    func testTypedTriggersMigrationLeavesFreshAndDisabledInstallsOptedOut() throws {
        for enabled in [nil, false] as [Bool?] {
            let suite = "AIPreferencesCoverageTests.typedTriggersFresh.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if let enabled { defaults.set(enabled, forKey: AIPreferences.enabledKey) }

            XCTAssertTrue(AIPreferences.migrateTypedTriggersOptInIfNeeded(defaults: defaults))
            XCTAssertEqual(defaults.object(forKey: AIPreferences.typedTriggersEnabledKey) as? Bool, false)
            // A later explicit AI toggle must not opt a fresh install into background monitoring.
            defaults.set(true, forKey: AIPreferences.enabledKey)
            XCTAssertFalse(AIPreferences.migrateTypedTriggersOptInIfNeeded(defaults: defaults))
            XCTAssertFalse(SelectionMonitor(defaults: defaults).isFeatureEnabled)
        }
    }

    func testAIPreferencesOutputMode() {
        let original = AIPreferences.outputMode(for: .proofread)
        AIPreferences.setOutputMode(.direct, for: .proofread)
        XCTAssertEqual(AIPreferences.outputMode(for: .proofread), .direct)

        AIPreferences.resetOutputMode(for: .proofread)
        XCTAssertEqual(AIPreferences.outputMode(for: .proofread), original)
    }

    func testAIPreferencesMarkdownRemoval() {
        let original = AIPreferences.removesMarkdown
        defer { AIPreferences.removesMarkdown = original }

        AIPreferences.removesMarkdown = true
        XCTAssertTrue(AIPreferences.removesMarkdown)
        XCTAssertEqual(AIPreferences.voiceMarkdownPolicy, .strip)

        AIPreferences.removesMarkdown = false
        XCTAssertFalse(AIPreferences.removesMarkdown)
        XCTAssertEqual(AIPreferences.voiceMarkdownPolicy, .preserve)
    }

    func testAIPreferencesTypedPathAllowlist() {
        let original = AIPreferences.typedPathAllowlist
        defer { AIPreferences.typedPathAllowlist = original }

        AIPreferences.typedPathAllowlist = []
        XCTAssertTrue(AIPreferences.isTypedPathAllowed(bundleID: "com.apple.Safari"))

        AIPreferences.addTypedPathApp("com.apple.Safari")
        XCTAssertTrue(AIPreferences.isTypedPathAllowed(bundleID: "com.apple.safari"))
        XCTAssertFalse(AIPreferences.isTypedPathAllowed(bundleID: "com.apple.Notes"))
        XCTAssertFalse(AIPreferences.isTypedPathAllowed(bundleID: ""))

        AIPreferences.removeTypedPathApps(["com.apple.Safari"])
        XCTAssertTrue(AIPreferences.typedPathAllowlist.isEmpty)
    }

    func testAIPreferencesSemanticRouting() {
        let original = AIPreferences.isSemanticRoutingEnabled
        defer { AIPreferences.isSemanticRoutingEnabled = original }

        AIPreferences.isSemanticRoutingEnabled = true
        XCTAssertTrue(AIPreferences.isSemanticRoutingEnabled)
        AIPreferences.isSemanticRoutingEnabled = false
        XCTAssertFalse(AIPreferences.isSemanticRoutingEnabled)
    }

    func testAIPreferencesProviderModeAndLocalModelOverride() {
        let originalMode = AIPreferences.providerMode
        let originalOverride = AIPreferences.localModelOverride
        let originalVoiceModel = VoicePreferences.localLLMModel
        defer {
            AIPreferences.providerMode = originalMode
            AIPreferences.localModelOverride = originalOverride
            VoicePreferences.localLLMModel = originalVoiceModel
        }

        for mode in AIProviderMode.allCases {
            AIPreferences.providerMode = mode
            XCTAssertEqual(AIPreferences.providerMode, mode)
            XCTAssertFalse(mode.localizationKey.isEmpty)
        }

        VoicePreferences.localLLMModel = "llama3.2:3b"
        AIPreferences.localModelOverride = nil
        XCTAssertEqual(AIPreferences.effectiveLocalModel, "llama3.2:3b")

        AIPreferences.localModelOverride = "   "
        XCTAssertNil(AIPreferences.localModelOverride)
        XCTAssertEqual(AIPreferences.effectiveLocalModel, "llama3.2:3b")

        AIPreferences.localModelOverride = "qwen2.5:7b"
        XCTAssertEqual(AIPreferences.localModelOverride, "qwen2.5:7b")
        XCTAssertEqual(AIPreferences.effectiveLocalModel, "qwen2.5:7b")
    }

    func testLocalLLMIsOptInProviderModeDefaultsToAppleIntelligence() {
        let defaults = UserDefaults.standard
        let stored = defaults.object(forKey: AIPreferences.providerModeKey)
        defer {
            if let stored {
                defaults.set(stored, forKey: AIPreferences.providerModeKey)
            } else {
                defaults.removeObject(forKey: AIPreferences.providerModeKey)
            }
        }

        defaults.removeObject(forKey: AIPreferences.providerModeKey)
        XCTAssertEqual(
            AIPreferences.providerMode,
            .appleIntelligence,
            "with no stored choice, selected text must never be routed to a local LLM server"
        )
        defaults.set("not-a-mode", forKey: AIPreferences.providerModeKey)
        XCTAssertEqual(AIPreferences.providerMode, .appleIntelligence)

        // An explicit choice of Automatic still keeps its documented fallback.
        AIPreferences.providerMode = .automatic
        XCTAssertEqual(AIPreferences.providerMode, .automatic)
    }

    func testLocalizationKeys() {
        let avail: AIModelAvailability = .available
        XCTAssertEqual(avail.localizationKey, "ai.availability.available")
        XCTAssertEqual(AIModelAvailability.unavailable(.unsupportedOS).localizationKey, "ai.availability.unsupportedOS")
        XCTAssertEqual(AIModelAvailability.unavailable(.buildLacksFoundationModels).localizationKey, "ai.availability.buildLacksFoundationModels")
        XCTAssertEqual(AIModelAvailability.unavailable(.deviceNotEligible).localizationKey, "ai.availability.deviceNotEligible")
        XCTAssertEqual(AIModelAvailability.unavailable(.appleIntelligenceNotEnabled).localizationKey, "ai.availability.notEnabled")
        XCTAssertEqual(AIModelAvailability.unavailable(.modelNotReady).localizationKey, "ai.availability.modelNotReady")
        XCTAssertEqual(AIModelAvailability.unavailable(.localServerUnreachable).localizationKey, "ai.availability.localServerUnreachable")
        XCTAssertEqual(AIModelAvailability.unavailable(.localEndpointInvalid).localizationKey, "ai.availability.localEndpointInvalid")
        XCTAssertEqual(AIModelAvailability.unavailable(.cloudConsentRequired).localizationKey, "ai.availability.cloudConsentRequired")
        XCTAssertEqual(AIModelAvailability.unavailable(.cloudAPIKeyMissing).localizationKey, "ai.availability.cloudAPIKeyMissing")
        XCTAssertEqual(AIModelAvailability.unavailable(.cloudKeychainUnavailable).localizationKey, "ai.availability.cloudKeychainUnavailable")

        let errs: [AITransformError] = [
            .unavailable(.unsupportedOS), .busy, .concurrentRequests, .emptyInput,
            .missingInstructions, .inputTooLarge(estimatedTokens: 10, contextSize: 5),
            .guardrailViolation, .exceededContextWindowSize, .rateLimited,
            .unsupportedLanguageOrLocale, .assetsUnavailable, .decodingFailure,
            .responseTruncated,
            .refusal, .unsupportedGuide, .languageDrift, .unexpectedRewrite,
            .promptEcho, .discarded, .deferredBySystem, .localServerUnreachable,
            .localEndpointInvalid, .localResponseTooLarge, .cloudConsentRequired,
            .cloudAPIKeyMissing, .cloudKeychainUnavailable, .cloudAuthenticationFailed,
            .cloudQuotaExhausted, .cloudRequestTimedOut, .cloudProviderUnreachable,
            .cloudResponseTooLarge, .unknown("err")
        ]
        for err in errs {
            XCTAssertFalse(err.localizationKey.isEmpty)
        }
    }

    // MARK: - PaletteToolRouter

    func testPaletteToolRouterSanitize() {
        XCTAssertEqual(PaletteToolRouter.sanitize("  valid single line  "), "valid single line")
        XCTAssertNil(PaletteToolRouter.sanitize(""))
        XCTAssertNil(PaletteToolRouter.sanitize("   \n   "))
        XCTAssertNil(PaletteToolRouter.sanitize("line1\nline2"))
        XCTAssertNil(PaletteToolRouter.sanitize(String(repeating: "a", count: 401)))
    }

    func testPaletteToolRouterShouldAttemptRouting() {
        let origMaster = AIPreferences.isEnabled
        let origSemantic = AIPreferences.isSemanticRoutingEnabled
        defer {
            AIPreferences.isEnabled = origMaster
            AIPreferences.isSemanticRoutingEnabled = origSemantic
        }

        AIPreferences.isEnabled = false
        AIPreferences.isSemanticRoutingEnabled = false
        XCTAssertFalse(PaletteToolRouter.shouldAttemptRouting(query: "valid query"))

        AIPreferences.isEnabled = true
        AIPreferences.isSemanticRoutingEnabled = true
        XCTAssertTrue(PaletteToolRouter.shouldAttemptRouting(query: "valid query"))
        XCTAssertFalse(PaletteToolRouter.shouldAttemptRouting(query: "abc"))
        XCTAssertFalse(PaletteToolRouter.shouldAttemptRouting(query: "= 1 + 2"))
        XCTAssertFalse(PaletteToolRouter.shouldAttemptRouting(query: "> prompt"))
    }

    func testPaletteToolRouterRouteWithEngine() async {
        let origMaster = AIPreferences.isEnabled
        let origSemantic = AIPreferences.isSemanticRoutingEnabled
        defer {
            AIPreferences.isEnabled = origMaster
            AIPreferences.isSemanticRoutingEnabled = origSemantic
        }

        AIPreferences.isEnabled = true
        AIPreferences.isSemanticRoutingEnabled = true

        let engine: PaletteToolRouter.RoutingEngine = { query in
            return "routed result for \(query)"
        }

        let result = await PaletteToolRouter.route(query: "what day is today?", engine: engine)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.text, "routed result for what day is today?")

        // Engine returns prose with newlines -> rejected
        let multilineEngine: PaletteToolRouter.RoutingEngine = { _ in "line 1\nline 2" }
        let multilineResult = await PaletteToolRouter.route(query: "what day is today?", engine: multilineEngine)
        XCTAssertNil(multilineResult)
    }

    // MARK: - SnippetTagSuggester

    func testSnippetTagSuggesterShouldSuggest() {
        XCTAssertFalse(SnippetTagSuggester.shouldSuggest(body: "too short", isSecret: false))
        XCTAssertFalse(SnippetTagSuggester.shouldSuggest(body: "a sufficiently long snippet body to suggest", isSecret: true))
        XCTAssertTrue(SnippetTagSuggester.shouldSuggest(body: "a sufficiently long snippet body to suggest", isSecret: false))
    }

    func testSnippetTagSuggesterNormalizedTags() {
        let raw = ["#Swift", "iOS-Dev", "a very long tag exceeding the max length by far", "has;semicolon", "too many words in this tag here", "duplicate", "DUPLICATE"]
        let tags = SnippetTagSuggester.normalizedTags(raw, existing: [])
        XCTAssertTrue(tags.contains("swift"))
        XCTAssertTrue(tags.contains("ios-dev"))
        XCTAssertFalse(tags.contains("has;semicolon"))
        XCTAssertEqual(tags.filter { $0 == "duplicate" }.count, 1)
    }

    func testSnippetTagSuggesterResolvedGroupName() {
        let groups = ["Work", "Personal", "Code Snippets"]
        XCTAssertEqual(SnippetTagSuggester.resolvedGroupName("work", in: groups), "Work")
        XCTAssertEqual(SnippetTagSuggester.resolvedGroupName("PERSONAL", in: groups), "Personal")
        XCTAssertNil(SnippetTagSuggester.resolvedGroupName("Unknown", in: groups))
        XCTAssertNil(SnippetTagSuggester.resolvedGroupName(nil, in: groups))
    }

    func testSnippetTagSuggesterSuggestWithMockEngine() async {
        let origMaster = AIPreferences.isEnabled
        let origSuggest = SnippetTagSuggester.isEnabled
        defer {
            AIPreferences.isEnabled = origMaster
            SnippetTagSuggester.isEnabled = origSuggest
        }

        AIPreferences.isEnabled = true
        SnippetTagSuggester.isEnabled = true

        let mockEngine: SnippetTagSuggester.TaggingEngine = { _ in
            return SnippetTagSuggester.RawTagging(tags: ["swift", "macos"], group: "work")
        }

        let suggestion = await SnippetTagSuggester.suggest(
            title: "Test",
            body: "A long enough body for snippet suggestion testing",
            isSecret: false,
            existingTags: [],
            groupNames: ["Work"],
            engine: mockEngine
        )

        XCTAssertEqual(suggestion.tags, ["swift", "macos"])
        XCTAssertEqual(suggestion.groupName, "Work")
    }
}
