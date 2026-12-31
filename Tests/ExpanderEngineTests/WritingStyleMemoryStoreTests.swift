import Foundation
import XCTest
@testable import ExpanderEngine

final class WritingStyleMemoryStoreTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-style-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeStore(
        fileName: String = WritingStyleMemoryStore.archiveFileName,
        keyStore: InMemoryWritingStyleKeyStore = InMemoryWritingStyleKeyStore(),
        appRuleStore: AppRuleStore? = nil,
        voiceDictionaryProvider: @escaping @Sendable () -> [String: String] = { [:] },
        isSecureEventInputEnabled: @escaping @Sendable () -> Bool = { false },
        isSecureFieldFocused: @escaping @Sendable () -> Bool = { false }
    ) -> WritingStyleMemoryStore {
        let rules = appRuleStore ?? AppRuleStore(
            fileURL: tempDir.appendingPathComponent("app-rules-\(UUID().uuidString).json")
        )
        return WritingStyleMemoryStore(
            fileURL: tempDir.appendingPathComponent(fileName),
            keyStore: keyStore,
            appRuleStore: rules,
            voiceDictionaryProvider: voiceDictionaryProvider,
            isSecureEventInputEnabled: isSecureEventInputEnabled,
            isSecureFieldFocused: isSecureFieldFocused
        )
    }

    /// Sentences from earlier results are the user's text from somewhere else. Quoted in a
    /// prompt, a small model copies them into an unrelated answer.
    func testStoredPhrasesNeverEnterThePrompt() throws {
        let store = makeStore()
        XCTAssertTrue(store.recordRepeatedPhrase("Thanks for sending the contract", bundleID: "com.apple.mail"))
        XCTAssertTrue(store.recordVocabularyTerm("Kubernetes", spoken: "kube", source: .voiceDictionary))
        for bundleID in ["com.apple.mail", "com.tinyspeck.slackmacgap"] {
            let summary = try XCTUnwrap(store.buildPromptContext(for: bundleID)).summary
            XCTAssertTrue(summary.contains("Kubernetes"))
            XCTAssertFalse(summary.contains("contract"), bundleID)
        }
    }

    // MARK: - Encrypted Persistence & Key Isolation

    func testEncryptedPersistenceRoundTripAndNoPlaintextLeakOnDisk() throws {
        let keyStore = InMemoryWritingStyleKeyStore()
        let archiveURL = tempDir.appendingPathComponent(WritingStyleMemoryStore.archiveFileName)
        let store = WritingStyleMemoryStore(
            fileURL: archiveURL,
            keyStore: keyStore,
            appRuleStore: AppRuleStore(fileURL: tempDir.appendingPathComponent("rules.json")),
            voiceDictionaryProvider: { [:] },
            isSecureEventInputEnabled: { false },
            isSecureFieldFocused: { false }
        )

        XCTAssertTrue(store.recordVocabularyTerm("Kubernetes", spoken: "kube", source: .voiceDictionary))
        XCTAssertTrue(store.recordRepeatedPhrase("Thanks for taking a look at this"))
        XCTAssertTrue(store.setAppToneOverride("concise technical", for: "com.apple.dt.Xcode"))

        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        let rawArchive = try Data(contentsOf: archiveURL)
        // Lossy on purpose: plaintext hidden among non-UTF-8 ciphertext bytes must still be found.
        // swiftlint:disable:next optional_data_string_conversion
        let rawText = String(decoding: rawArchive, as: UTF8.self)
        XCTAssertFalse(rawText.contains("Kubernetes"), "writing-style.enc must not contain plaintext vocabulary")
        XCTAssertFalse(
            rawText.contains("Thanks for taking a look at this"),
            "writing-style.enc must not contain plaintext phrases"
        )
        XCTAssertFalse(rawText.contains("concise technical"), "writing-style.enc must not contain plaintext tone hints")

        // Reload from disk using the same dedicated key store.
        let reloaded = WritingStyleMemoryStore(
            fileURL: archiveURL,
            keyStore: keyStore,
            appRuleStore: AppRuleStore(fileURL: tempDir.appendingPathComponent("rules-reload.json")),
            voiceDictionaryProvider: { [:] },
            isSecureEventInputEnabled: { false },
            isSecureFieldFocused: { false }
        )

        XCTAssertEqual(reloaded.resolvedVocabulary().map(\.term), ["Kubernetes"])
        XCTAssertEqual(reloaded.storedPhrases().map(\.text), ["Thanks for taking a look at this"])
        let context = reloaded.buildPromptContext(for: "com.apple.dt.Xcode")
        XCTAssertNotNil(context)
        XCTAssertTrue(context?.summary.contains("Kubernetes") ?? false)
        XCTAssertTrue(context?.summary.contains("concise technical") ?? false)

        // Separate key store cannot decrypt the archive and fails closed.
        let wrongKeyStore = InMemoryWritingStyleKeyStore()
        let unreadable = WritingStyleMemoryStore(
            fileURL: archiveURL,
            keyStore: wrongKeyStore,
            appRuleStore: AppRuleStore(fileURL: tempDir.appendingPathComponent("rules-wrong.json")),
            voiceDictionaryProvider: { [:] },
            isSecureEventInputEnabled: { false },
            isSecureFieldFocused: { false }
        )
        XCTAssertTrue(unreadable.resolvedVocabulary().isEmpty)
        XCTAssertTrue(unreadable.storedPhrases().isEmpty)
    }

    // The asserted strings are SecretStore's existing Keychain identifiers.
    // swiftlint:disable:next inclusive_language
    func testDedicatedKeychainIdentifiersAreSeparateFromSecretStoreMasterKey() {
        XCTAssertNotEqual(KeychainWritingStyleKeyStore.defaultServiceName, "com.devtype.masterkey")
        XCTAssertNotEqual(KeychainWritingStyleKeyStore.defaultAccountName, "com.devtype.masterkey")
        XCTAssertEqual(WritingStyleMemoryStore.archiveFileName, "writing-style.enc")
    }

    // MARK: - Voice Dictionary Bridge

    func testVoiceDictionaryBridgeMergesVocabularyAndPreservesVoiceReads() {
        let voiceDictionary = ["kube": "Kubernetes", "dev type": "DevType"]
        let store = makeStore(voiceDictionaryProvider: { voiceDictionary })

        // Bridged terms are immediately readable without mutating VoicePreferences.
        let initialTerms = Set(store.resolvedVocabulary().map(\.term))
        XCTAssertTrue(initialTerms.contains("Kubernetes"))
        XCTAssertTrue(initialTerms.contains("DevType"))

        // Syncing persists the terms into the encrypted store.
        XCTAssertTrue(store.syncVoiceDictionary(voiceDictionary))
        let entries = store.inspectEntries()
        XCTAssertTrue(entries.contains { $0.kind == .vocabulary && $0.title == "Kubernetes" })

        // Deleting a bridged entry removes it from Writing Memory without touching Voice's dictionary.
        if let kubeEntry = entries.first(where: { $0.kind == .vocabulary && $0.title == "Kubernetes" }) {
            XCTAssertTrue(store.deleteEntry(id: kubeEntry.id))
        } else {
            XCTFail("Expected Kubernetes entry in inspector")
        }
        XCTAssertFalse(store.resolvedVocabulary().contains { $0.term == "Kubernetes" })
        XCTAssertEqual(voiceDictionary["kube"], "Kubernetes")
    }

    // MARK: - Fail-Closed Capture Gates

    func testFailClosedCaptureGatesRejectSecureInputSecureFieldMutedAppAndSecrets() {
        let appRules = AppRuleStore(fileURL: tempDir.appendingPathComponent("rules-gates.json"))
        appRules.setEnabled(false, for: "com.1password.1password")
        appRules.setStylePreferences(
            learningPolicy: .pause,
            toneHint: nil,
            for: "com.apple.mail"
        )

        // 1. Secure Event Input enabled -> refuse capture
        let secureInputStore = makeStore(
            appRuleStore: appRules,
            isSecureEventInputEnabled: { true },
            isSecureFieldFocused: { false }
        )
        XCTAssertFalse(secureInputStore.canCapture(bundleID: "com.apple.Notes"))
        XCTAssertFalse(secureInputStore.recordRepeatedPhrase("See you tomorrow morning"))
        XCTAssertFalse(secureInputStore.recordAcceptedTransform(output: "See you tomorrow morning"))
        XCTAssertTrue(secureInputStore.storedPhrases().isEmpty)

        // 2. Secure text field focused -> refuse capture
        let secureFieldStore = makeStore(
            appRuleStore: appRules,
            isSecureEventInputEnabled: { false },
            isSecureFieldFocused: { true }
        )
        XCTAssertFalse(secureFieldStore.canCapture(bundleID: "com.apple.Notes"))
        XCTAssertFalse(secureFieldStore.recordVocabularyTerm("GraphQL"))
        XCTAssertTrue(secureFieldStore.resolvedVocabulary().isEmpty)

        // 3. Muted / paused apps, SecretModel, and secret SnippetModel -> refuse capture
        let normalStore = makeStore(appRuleStore: appRules)
        XCTAssertFalse(normalStore.canCapture(bundleID: "com.1password.1password"))
        XCTAssertFalse(normalStore.recordRepeatedPhrase("Approved phrase here", bundleID: "com.1password.1password"))
        XCTAssertFalse(normalStore.canCapture(bundleID: "com.apple.mail"))
        XCTAssertFalse(normalStore.recordAcceptedTransform(output: "Approved phrase here", bundleID: "com.apple.mail"))

        let secretModel = SecretModel(title: "API Key")
        XCTAssertFalse(normalStore.record(secret: secretModel))

        let secretSnippet = SnippetModel(
            title: "Secret Token",
            triggerKeyword: ";sec",
            replacementText: "never capture this secret phrase",
            isSecret: true
        )
        XCTAssertFalse(normalStore.record(snippet: secretSnippet))

        // 4. Secret-like / ineligible strings rejected by TypedRepetitionDetector.isEligible
        XCTAssertFalse(normalStore.recordRepeatedPhrase("ghp_1234567890abcdef1234567890abcdef1234"))
        XCTAssertFalse(normalStore.recordAcceptedTransform(output: "secret output", isSecret: true))
        XCTAssertTrue(normalStore.storedPhrases().isEmpty)

        // 5. Global pause blocks capture until resumed
        normalStore.setPaused(true)
        XCTAssertFalse(normalStore.recordRepeatedPhrase("Please let me know if that works"))
        normalStore.setPaused(false)
        XCTAssertTrue(normalStore.recordRepeatedPhrase("Please let me know if that works"))
        XCTAssertEqual(normalStore.storedPhrases().count, 1)
    }

    // MARK: - Reset & Salt Rotation

    func testResetWipesArchiveClearsEntriesAndRotatesSalt() {
        let keyStore = InMemoryWritingStyleKeyStore()
        let store = makeStore(keyStore: keyStore)
        let originalSalt = store.saltFingerprint

        XCTAssertTrue(store.recordVocabularyTerm("SwiftUI"))
        XCTAssertTrue(store.recordRepeatedPhrase("Sounds good to me"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.archiveURL.path))

        store.reset()

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.archiveURL.path))
        XCTAssertTrue(store.resolvedVocabulary().isEmpty)
        XCTAssertTrue(store.storedPhrases().isEmpty)
        XCTAssertNotEqual(store.saltFingerprint, originalSalt, "Reset must rotate the local salt")
    }

    // MARK: - AppRule Style Preferences

    func testAppRuleStylePolicyAndToneHintPersistAcrossReload() {
        let rulesURL = tempDir.appendingPathComponent("app-rules-style.json")
        let store = AppRuleStore(fileURL: rulesURL)

        store.setStylePreferences(
            learningPolicy: .inherit,
            toneHint: "concise, direct engineering notes",
            for: "com.tinyspeck.slackmacgap"
        )
        store.setStylePreferences(
            learningPolicy: .mute,
            toneHint: nil,
            for: "com.apple.Terminal"
        )

        let reloaded = AppRuleStore(fileURL: rulesURL)
        XCTAssertEqual(reloaded.styleLearningPolicy(for: "com.tinyspeck.slackmacgap"), .inherit)
        XCTAssertEqual(reloaded.styleToneHint(for: "com.tinyspeck.slackmacgap"), "concise, direct engineering notes")
        XCTAssertEqual(reloaded.styleLearningPolicy(for: "com.apple.Terminal"), .mute)
    }

    // MARK: - Bounded Prompt Context & Pipeline Injection

    func testPromptContextRespectsTokenBudgetAndAppMute() {
        let appRules = AppRuleStore(fileURL: tempDir.appendingPathComponent("rules-budget.json"))
        appRules.setEnabled(false, for: "com.muted.app")
        appRules.setStylePreferences(
            learningPolicy: .inherit,
            toneHint: "crisp and formal",
            for: "com.apple.Notes"
        )

        let store = makeStore(appRuleStore: appRules)
        for index in 0..<40 {
            store.recordVocabularyTerm("CustomDomainTerm\(index)")
        }
        store.recordRepeatedPhrase("Please share any feedback by Friday")

        let context = store.buildPromptContext(for: "com.apple.Notes", maxTokens: 64)
        XCTAssertNotNil(context)
        if let context {
            XCTAssertLessThanOrEqual(context.estimatedTokens, 64)
            XCTAssertTrue(context.summary.contains("crisp and formal"))
        }

        // Muted app receives zero style injection.
        XCTAssertNil(store.buildPromptContext(for: "com.muted.app", maxTokens: 64))

        // Pipeline and LocalHTTPTransformBackend include bounded style instructions.
        let pipelineInstructions = AITransformPipeline.resolvedInstructions(
            kind: .rewrite,
            customInstructions: nil,
            styleContext: context?.summary
        )
        XCTAssertTrue(pipelineInstructions.contains("crisp and formal"))

        let httpInstructions = LocalHTTPTransformBackend.resolvedInstructions(
            kind: .rewrite,
            customInstructions: nil,
            styleContext: context?.summary
        )
        XCTAssertTrue(httpInstructions.contains("crisp and formal"))
    }

    // MARK: - Local-Only Provenance Gate in AITransformRouter

    func testRouterInjectsStyleContextOnlyIntoVerifiedLocalBackends() async throws {
        let store = makeStore()
        XCTAssertTrue(store.recordVocabularyTerm("DevType"))
        XCTAssertTrue(store.setAppToneOverride("friendly concise", for: "com.apple.Notes"))

        let loopbackEndpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let localBackend = RecordingStyleBackend(
            backendID: "local.http",
            executionLocality: .verifiedLocal
        )
        let localRouter = AITransformRouter(
            appleBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            endpointProvider: { loopbackEndpoint },
            isEnabledProvider: { true },
            styleMemoryStore: store,
            frontmostBundleIDProvider: { "com.apple.Notes" }
        )

        let localResult = await localRouter.transform(
            kind: .rewrite,
            input: "hello world",
            customInstructions: nil,
            bundleID: "com.apple.Notes"
        )
        if case .failure(let error) = localResult {
            XCTFail("Expected local transform success, got \(error)")
        }
        let capturedLocalStyle = localBackend.lastCapturedStyleContext
        XCTAssertNotNil(capturedLocalStyle, "Verified loopback local backend must receive style context")
        XCTAssertTrue(capturedLocalStyle?.contains("DevType") ?? false)

        // External / cloud backend must NEVER receive style context.
        let cloudBackend = RecordingStyleBackend(
            backendID: "cloud.external",
            executionLocality: .externalCloud
        )
        let cloudRouter = AITransformRouter(
            appleBackend: nil,
            localBackend: cloudBackend,
            providerModeProvider: { .localLLM },
            endpointProvider: { loopbackEndpoint },
            isEnabledProvider: { true },
            styleMemoryStore: store,
            frontmostBundleIDProvider: { "com.apple.Notes" }
        )

        let cloudResult = await cloudRouter.transform(
            kind: .rewrite,
            input: "hello world",
            customInstructions: nil,
            bundleID: "com.apple.Notes"
        )
        if case .failure(let error) = cloudResult {
            XCTFail("Expected stub cloud transform success, got \(error)")
        }
        XCTAssertNil(
            cloudBackend.lastCapturedStyleContext,
            "External/cloud backend must never receive personal writing-style context"
        )

        // Non-loopback endpoint on local.http must also fail closed and strip style context.
        let remoteEndpoint = try XCTUnwrap(URL(string: "https://api.example.com/v1/chat/completions"))
        let remoteRouter = AITransformRouter(
            appleBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            endpointProvider: { remoteEndpoint },
            isEnabledProvider: { true },
            styleMemoryStore: store,
            frontmostBundleIDProvider: { "com.apple.Notes" }
        )
        let remoteResult = await remoteRouter.transform(
            kind: .rewrite,
            input: "hello world",
            customInstructions: nil,
            bundleID: "com.apple.Notes"
        )
        if case .failure(let error) = remoteResult {
            XCTFail("Expected stub remote transform success, got \(error)")
        }
        XCTAssertNil(
            localBackend.lastCapturedStyleContext,
            "Non-loopback HTTP endpoint must never receive personal writing-style context"
        )
    }
}

private final class RecordingStyleBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    let executionLocality: AITransformBackendLocality
    private let lock = UnfairLock()
    private var capturedStyleContext: String?

    var lastCapturedStyleContext: String? {
        lock.withLock { capturedStyleContext }
    }

    init(backendID: String, executionLocality: AITransformBackendLocality) {
        self.backendID = backendID
        self.executionLocality = executionLocality
    }

    func availability() async -> AIModelAvailability {
        .available
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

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
            styleContext: nil,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        styleContext: String?,
        after _: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        lock.withLock {
            capturedStyleContext = styleContext
        }
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        if let onPartial {
            completionQueue.async { onPartial(input) }
        }
        once.complete(.success(input))
        return handle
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
            styleContext: nil
        )
    }

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        styleContext: String?
    ) async -> Result<String, AITransformError> {
        lock.withLock {
            capturedStyleContext = styleContext
        }
        return .success(input)
    }
}
