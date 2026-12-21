import Foundation
import XCTest
@testable import ExpanderEngine

final class AppIntentClassifierTests: XCTestCase {

    private func makeTempDir(prefix: String = "DevTypeAppIntent") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore() throws -> (AppRuleStore, URL) {
        let dir = try makeTempDir()
        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)
        return (AppRuleStore(fileURL: fileURL), dir)
    }

    // MARK: - Bundle ID & Browser URL Classification

    func testBundleIDClassificationCoversAllProfilesIncludingAIClients() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cases: [(String, AppIntentProfile)] = [
            ("com.apple.mail", .email),
            ("com.microsoft.Outlook", .email),
            ("com.tinyspeck.slackmacgap", .workChat),
            ("com.hnc.Discord", .workChat),
            ("com.apple.MobileSMS", .personalChat),
            ("net.whatsapp.WhatsApp", .personalChat),
            ("com.anthropic.claudefordesktop", .aiClient),
            ("com.openai.chat", .aiClient),
            ("com.todesktop.230313mzl4w4u92", .aiClient),
            ("com.apple.dt.Xcode", .code),
            ("com.microsoft.VSCode", .code),
            ("com.apple.Terminal", .code),
            ("notion.id", .docs),
            ("md.obsidian", .docs),
            ("com.apple.Notes", .docs),
            ("com.example.unknown", .neutral)
        ]

        for (bundleID, expected) in cases {
            let context = AppIntentClassifier.classify(
                bundleID: bundleID,
                browserURL: nil,
                appRuleStore: store,
                legacyToneOverrides: [:]
            )
            XCTAssertEqual(context.profile, expected, "Bundle ID \(bundleID) should classify as \(expected)")
            XCTAssertEqual(context.source, expected == .neutral ? .fallback : .bundleID)
        }
    }

    func testBrowserURLHostClassificationCoversWebApps() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cases: [(String, AppIntentProfile)] = [
            ("https://mail.google.com/mail/u/0/#inbox", .email),
            ("https://outlook.office.com/mail/", .email),
            ("https://app.slack.com/client/T123/C456", .workChat),
            ("https://discord.com/channels/1/2", .workChat),
            ("https://web.whatsapp.com/", .personalChat),
            ("https://claude.ai/new", .aiClient),
            ("https://chatgpt.com/c/abc", .aiClient),
            ("https://gemini.google.com/app", .aiClient),
            ("https://github.com/bharathvbcr/DevType/pulls", .code),
            ("https://docs.google.com/document/d/123", .docs),
            ("https://www.notion.so/workspace", .docs),
            ("https://example.org/page", .neutral)
        ]

        for (url, expected) in cases {
            let context = AppIntentClassifier.classify(
                bundleID: "com.apple.Safari",
                browserURL: url,
                appRuleStore: store,
                legacyToneOverrides: [:]
            )
            XCTAssertEqual(context.profile, expected, "URL \(url) should classify as \(expected)")
            XCTAssertEqual(context.source, expected == .neutral ? .fallback : .browserURL)
        }
    }

    // MARK: - Precedence Order

    func testStrictPrecedenceAppRuleBeatsLegacyVoiceBeatsBrowserURLBeatsBundleID() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let safariBundleID = "com.apple.Safari"
        let claudeURL = "https://claude.ai/chat"

        // 1. Browser URL wins over neutral browser bundle ID.
        let fromURL = AppIntentClassifier.classify(
            bundleID: safariBundleID,
            browserURL: claudeURL,
            appRuleStore: store,
            legacyToneOverrides: [:]
        )
        XCTAssertEqual(fromURL.profile, .aiClient)
        XCTAssertEqual(fromURL.source, .browserURL)

        // 2. Legacy voice override beats browser URL.
        let fromLegacy = AppIntentClassifier.classify(
            bundleID: safariBundleID,
            browserURL: claudeURL,
            appRuleStore: store,
            legacyToneOverrides: [safariBundleID: ToneCategory.email.rawValue]
        )
        XCTAssertEqual(fromLegacy.profile, .email)
        XCTAssertEqual(fromLegacy.source, .legacyVoiceOverride)

        // 3. AppRuleStore aiIntentProfile beats legacy voice override and browser URL.
        store.setAIIntentProfile(.code, for: safariBundleID)
        let fromAppRule = AppIntentClassifier.classify(
            bundleID: safariBundleID,
            browserURL: claudeURL,
            appRuleStore: store,
            legacyToneOverrides: [safariBundleID: ToneCategory.email.rawValue]
        )
        XCTAssertEqual(fromAppRule.profile, .code)
        XCTAssertEqual(fromAppRule.source, .appRuleOverride)
    }

    func testNilBundleIDAndNilURLFallbackToNeutral() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let context = AppIntentClassifier.classify(
            bundleID: nil,
            browserURL: nil,
            appRuleStore: store,
            legacyToneOverrides: [:]
        )
        XCTAssertEqual(context, .neutral)
    }

    // MARK: - AppRule & AppRuleStore Persistence

    func testAppRuleIntentFieldsPersistRoundTripAndSanitizeActionOrder() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)

        store.setAIIntentProfile(.aiClient, for: "  COM.ANTHROPIC.CLAUDEFORDESKTOP  ")
        store.setAIActionOrderOverride(
            [.promptEnhance, .custom, .condense, .promptEnhance],
            for: "com.anthropic.claudefordesktop"
        )

        let reloaded = AppRuleStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.aiIntentProfile(for: "com.anthropic.claudefordesktop"), .aiClient)
        XCTAssertEqual(
            reloaded.aiActionOrderOverride(for: "com.anthropic.claudefordesktop"),
            [.promptEnhance, .condense]
        )

        // Clearing action order override with only .custom or empty normalizes to nil.
        reloaded.setAIActionOrderOverride([.custom], for: "com.anthropic.claudefordesktop")
        XCTAssertNil(reloaded.aiActionOrderOverride(for: "com.anthropic.claudefordesktop"))
        // Profile override remains intact.
        XCTAssertEqual(reloaded.aiIntentProfile(for: "com.anthropic.claudefordesktop"), .aiClient)
    }

    func testLegacyV1AppRulesJSONDecodesCleanlyWithNilIntentFields() throws {
        let dir = try makeTempDir(prefix: "DevTypeLegacyAppRules")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent(LibraryPackage.appRulesFileName)

        let legacyJSON = """
        {
          "version": 1,
          "filterMode": "allExcept",
          "globalInjectionPolicy": {
            "backend": "auto",
            "postPasteActions": "all",
            "forcePlainText": true
          },
          "rules": [
            {
              "bundleID": "com.apple.mail",
              "enabled": false
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: fileURL)

        let store = AppRuleStore(fileURL: fileURL)
        let rule = try XCTUnwrap(store.rule(for: "com.apple.mail"))
        XCTAssertFalse(rule.enabled)
        XCTAssertNil(rule.aiIntentProfile)
        XCTAssertNil(rule.aiActionOrderOverride)
    }

    func testMutatingMuteOrInjectionPreservesAIIntentOverrides() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let bundleID = "com.apple.mail"
        store.setAIIntentProfile(.docs, for: bundleID)
        store.setAIActionOrderOverride([.proofread, .condense], for: bundleID)

        store.setEnabled(false, for: bundleID)
        XCTAssertEqual(store.aiIntentProfile(for: bundleID), .docs)
        XCTAssertEqual(store.aiActionOrderOverride(for: bundleID), [.proofread, .condense])

        store.setEnabled(true, for: bundleID)
        XCTAssertEqual(store.aiIntentProfile(for: bundleID), .docs)
        XCTAssertEqual(store.aiActionOrderOverride(for: bundleID), [.proofread, .condense])

        store.replaceMutedApps(["com.other.app"])
        XCTAssertEqual(store.aiIntentProfile(for: bundleID), .docs)
        XCTAssertEqual(store.aiActionOrderOverride(for: bundleID), [.proofread, .condense])

        store.replaceInjectionPolicies(AppInjectionPolicySnapshot())
        XCTAssertEqual(store.aiIntentProfile(for: bundleID), .docs)
        XCTAssertEqual(store.aiActionOrderOverride(for: bundleID), [.proofread, .condense])
    }

    // MARK: - Palette Ranking

    func testPaletteRankingForProfilesAndOverrides() {
        let baseline = AITransformKind.palette(modelAvailable: true)
        let neutral = AITransformKind.palette(modelAvailable: true, intentProfile: .neutral)
        XCTAssertEqual(neutral, baseline)

        let aiClient = AITransformKind.palette(modelAvailable: true, intentProfile: .aiClient)
        XCTAssertEqual(aiClient.first, .promptEnhance)
        XCTAssertEqual(Set(aiClient), Set(baseline))
        XCTAssertEqual(aiClient.count, baseline.count)

        let overridden = AITransformKind.palette(
            modelAvailable: true,
            intentProfile: .aiClient,
            orderOverride: [.bulletize, .custom, .formal, .bulletize]
        )
        XCTAssertEqual(Array(overridden.prefix(2)), [.bulletize, .formal])
        XCTAssertFalse(overridden.contains(.custom))
        XCTAssertEqual(overridden.count, baseline.count)

        let localOnly = AITransformKind.palette(
            modelAvailable: false,
            intentProfile: .code,
            orderOverride: [.fixCode, .removeMarkdown]
        )
        XCTAssertTrue(localOnly.allSatisfy { !$0.requiresModel })
        XCTAssertEqual(localOnly.first, .removeMarkdown)
    }

    // MARK: - Pipeline Steering & Token Budget

    func testPipelineResolvedInstructionsAppendsSteeringAndRespectsExclusions() throws {
        let workChatContext = AppIntentContext(
            bundleID: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            profile: .workChat,
            source: .bundleID
        )
        let expectedSteering = try XCTUnwrap(AppIntentProfile.workChat.aiSteeringPrompt)

        // Steering-eligible prose kind includes Context: steering.
        let rewriteInstructions = AITransformPipeline.resolvedInstructions(
            kind: .rewrite,
            customInstructions: nil,
            intentContext: workChatContext
        )
        XCTAssertTrue(rewriteInstructions.contains("Context: \(expectedSteering)"))

        // Explicit customInstructions appear AFTER Context: steering so user instructions win.
        let withCustom = AITransformPipeline.resolvedInstructions(
            kind: .rewrite,
            customInstructions: "Use British spelling",
            intentContext: workChatContext
        )
        let contextRange = withCustom.range(of: "Context: \(expectedSteering)")
        let customRange = withCustom.range(of: "Additional instructions:\nUse British spelling")
        XCTAssertNotNil(contextRange)
        XCTAssertNotNil(customRange)
        if let contextRange, let customRange {
            XCTAssertLessThan(contextRange.lowerBound, customRange.lowerBound)
        }

        // Neutral context produces baseline instructions verbatim.
        let neutralInstructions = AITransformPipeline.resolvedInstructions(
            kind: .rewrite,
            customInstructions: nil,
            intentContext: .neutral
        )
        XCTAssertEqual(neutralInstructions, AITransformKind.rewrite.instructions)

        // Conflicting tone, translation, and rigid code/format kinds skip intent steering.
        let skippedKinds: [AITransformKind] = [
            .formal, .friendly, .translate, .translateTelugu, .translateHindi,
            .fixCode, .explainCode, .generateDocstring, .generateUnitTests,
            .gitCommitMessage, .sqlQuery, .toJson, .toMarkdown, .toTable, .removeMarkdown
        ]
        for kind in skippedKinds {
            let resolved = AITransformPipeline.resolvedInstructions(
                kind: kind,
                customInstructions: nil,
                intentContext: workChatContext
            )
            XCTAssertEqual(
                resolved,
                kind.instructions,
                "Kind \(kind.rawValue) must skip intent steering"
            )
        }
    }

    func testEverySteeringPromptStaysUnderThirtyTokens() {
        for profile in AppIntentProfile.allCases {
            guard let prompt = profile.aiSteeringPrompt else {
                XCTAssertEqual(profile, .neutral)
                continue
            }
            let estimatedTokens = AITokenBudget.estimateTokensHeuristic(prompt)
            XCTAssertLessThan(
                estimatedTokens,
                30,
                "Steering prompt for \(profile.rawValue) exceeded 30 tokens (\(estimatedTokens))"
            )
        }
    }

    // MARK: - Prompt Leak Guard

    func testPromptLeakGuardDetectsEveryIntentSteeringClauseAndExemptsUserText() {
        for profile in AppIntentProfile.allCases {
            guard let steering = profile.aiSteeringPrompt else { continue }
            let leakedOutput = "Context: \(steering)\nHere is your text."
            XCTAssertTrue(
                AIPromptLeakGuard.contaminated(output: leakedOutput, input: "original user text"),
                "AIPromptLeakGuard must flag leaked steering for \(profile.rawValue)"
            )
            let verdict = AIPromptLeakGuard.injectionVerdict(
                payload: leakedOutput,
                exempting: "original user text"
            )
            XCTAssertFalse(verdict.isClean)

            // User-authored input containing the same clause must be exempted.
            let exemptVerdict = AIPromptLeakGuard.injectionVerdict(
                payload: leakedOutput,
                exempting: leakedOutput
            )
            XCTAssertTrue(exemptVerdict.isClean)
        }
    }

    // MARK: - Router Context Forwarding

    private final class CapturingBackend: AITransformBackend, @unchecked Sendable {
        let backendID = "test.capturing"
        private let lock = NSLock()
        private(set) var prewarmContexts: [AppIntentContext?] = []
        private(set) var transformContexts: [AppIntentContext?] = []
        private(set) var streamingContexts: [AppIntentContext?] = []
        private(set) var asyncContexts: [AppIntentContext?] = []

        func availability() async -> AIModelAvailability { .available }

        func prewarm(kind: AITransformKind, customInstructions: String?) async {
            await prewarm(kind: kind, customInstructions: customInstructions, intentContext: nil)
        }

        func prewarm(
            kind: AITransformKind,
            customInstructions: String?,
            intentContext: AppIntentContext?
        ) async {
            lock.lock()
            prewarmContexts.append(intentContext)
            lock.unlock()
        }

        func transform(
            kind: AITransformKind,
            input: String,
            customInstructions: String?,
            after previous: AITransformDiscardHandle?,
            completionQueue: DispatchQueue,
            completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
        ) -> AITransformDiscardHandle {
            transform(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                intentContext: nil,
                after: previous,
                completionQueue: completionQueue,
                completion: completion
            )
        }

        func transform(
            kind: AITransformKind,
            input: String,
            customInstructions: String?,
            intentContext: AppIntentContext?,
            after previous: AITransformDiscardHandle?,
            completionQueue: DispatchQueue,
            completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
        ) -> AITransformDiscardHandle {
            lock.lock()
            transformContexts.append(intentContext)
            lock.unlock()
            let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
            once.complete(.success(input))
            return AITransformDiscardHandle(once: once)
        }

        func transformStreaming(
            kind: AITransformKind,
            input: String,
            customInstructions: String?,
            after previous: AITransformDiscardHandle?,
            onPartial: (@Sendable (String?) -> Void)?,
            completionQueue: DispatchQueue,
            completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
        ) -> AITransformDiscardHandle {
            transformStreaming(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                intentContext: nil,
                after: previous,
                onPartial: onPartial,
                completionQueue: completionQueue,
                completion: completion
            )
        }

        func transformStreaming(
            kind: AITransformKind,
            input: String,
            customInstructions: String?,
            intentContext: AppIntentContext?,
            after previous: AITransformDiscardHandle?,
            onPartial: (@Sendable (String?) -> Void)?,
            completionQueue: DispatchQueue,
            completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
        ) -> AITransformDiscardHandle {
            lock.lock()
            streamingContexts.append(intentContext)
            lock.unlock()
            let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
            once.complete(.success(input))
            return AITransformDiscardHandle(once: once)
        }

        func transform(
            kind: AITransformKind,
            input: String,
            customInstructions: String?
        ) async -> Result<String, AITransformError> {
            await transform(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                intentContext: nil
            )
        }

        func transform(
            kind: AITransformKind,
            input: String,
            customInstructions: String?,
            intentContext: AppIntentContext?
        ) async -> Result<String, AITransformError> {
            lock.lock()
            asyncContexts.append(intentContext)
            lock.unlock()
            return .success(input)
        }
    }

    func testRouterForwardsIntentContextAcrossAllMethods() async {
        let backend = CapturingBackend()
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true }
        )
        let context = AppIntentContext(
            bundleID: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            profile: .workChat,
            source: .bundleID
        )

        await router.prewarm(kind: .proofread, customInstructions: nil, intentContext: context)
        XCTAssertEqual(backend.prewarmContexts, [context])

        let asyncResult = await router.transform(
            kind: .rewrite,
            input: "hello",
            customInstructions: nil,
            intentContext: context
        )
        XCTAssertEqual(asyncResult, .success("hello"))
        XCTAssertEqual(backend.asyncContexts, [context])

        let transformExp = expectation(description: "transform completes")
        _ = router.transform(
            kind: .rewrite,
            input: "hello",
            customInstructions: nil,
            intentContext: context,
            after: nil,
            completionQueue: .main
        ) { _ in
            transformExp.fulfill()
        }
        await fulfillment(of: [transformExp], timeout: 2.0)
        XCTAssertEqual(backend.transformContexts, [context])

        let streamExp = expectation(description: "streaming completes")
        _ = router.transformStreaming(
            kind: .rewrite,
            input: "hello",
            customInstructions: nil,
            intentContext: context,
            after: nil,
            onPartial: nil,
            completionQueue: .main
        ) { _ in
            streamExp.fulfill()
        }
        await fulfillment(of: [streamExp], timeout: 2.0)
        XCTAssertEqual(backend.streamingContexts, [context])
    }

    // MARK: - Voice Compatibility & AppRuleStore Override

    func testVoiceToneCategoryCompatibilityAndAppRuleOverride() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(ToneCategory.category(forBundleID: "com.apple.mail"), .email)
        XCTAssertEqual(ToneCategory.category(forBundleID: "com.tinyspeck.slackmacgap"), .workChat)
        XCTAssertEqual(ToneCategory.category(forBundleID: "com.apple.MobileSMS"), .personalChat)
        XCTAssertEqual(ToneCategory.category(forBundleID: "com.apple.dt.Xcode"), .code)
        XCTAssertEqual(ToneCategory.category(forBundleID: "com.unknown.app"), .neutral)

        // AppRuleStore override maps .docs -> .email and .aiClient -> .neutral for Voice.
        store.setAIIntentProfile(.docs, for: "com.apple.dt.Xcode")
        let docsSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.dt.Xcode",
            processIdentifier: 123,
            generation: SessionGeneration(rawValue: 1),
            appRuleStore: store
        )
        XCTAssertEqual(docsSnapshot.toneCategory, .email)

        store.setAIIntentProfile(.aiClient, for: "com.apple.mail")
        let aiClientSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.mail",
            processIdentifier: 124,
            generation: SessionGeneration(rawValue: 2),
            appRuleStore: store
        )
        XCTAssertEqual(aiClientSnapshot.toneCategory, .neutral)
    }

    // MARK: - BrowserURLBridge Cached PID Lookup

    func testBrowserURLBridgeCachedURLForProcessID() {
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in .url("https://claude.ai/new") },
            cacheTTL: 60
        )
        XCTAssertNil(bridge.cachedURL(forProcessID: 4_242))

        let key = BrowserURLCacheKey(processID: 4_242, windowTitle: "Claude")
        let resolved = bridge.resolveBlocking(key: key, bundleID: "com.apple.Safari")
        XCTAssertEqual(resolved, .url("https://claude.ai/new"))
        XCTAssertEqual(bridge.cachedURL(forProcessID: 4_242), "https://claude.ai/new")
        XCTAssertNil(bridge.cachedURL(forProcessID: 9_999))
    }
}
