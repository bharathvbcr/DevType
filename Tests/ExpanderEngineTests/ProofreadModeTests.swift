import XCTest
@testable import ExpanderEngine

/// "Proofread every dictation before inserting it", built as the correction stage rather
/// than a pass bolted on after it.
///
/// That placement is the point: the stage already carries protected spans, the validator,
/// the deadline and fallback-to-raw. A second pass after insertion would have inherited none
/// of it — a model that decided to answer the transcript instead of proofreading it would
/// have gone straight into the document.
final class ProofreadModeTests: XCTestCase {

    private var previousMode = false
    private var previousAIEnabled = true

    override func setUp() {
        super.setUp()
        previousMode = VoicePreferences.isProofreadBeforeInsertEnabled
        previousAIEnabled = AIPreferences.isEnabled
    }

    override func tearDown() {
        VoicePreferences.isProofreadBeforeInsertEnabled = previousMode
        AIPreferences.isEnabled = previousAIEnabled
        super.tearDown()
    }

    // MARK: - Selection

    /// Off by default: it costs a round trip before the text lands, and the deterministic
    /// cleanup is enough for most dictation.
    func testProofreadModeIsOffByDefault() {
        UserDefaults.standard.removeObject(forKey: VoicePreferences.proofreadBeforeInsertKey)
        XCTAssertFalse(VoicePreferences.isProofreadBeforeInsertEnabled)
    }

    /// The mode applies whatever produced the transcript. Which recognizer was used does not
    /// change that the user asked for their words to be proofread.
    func testProofreadModeAppliesToEveryEngine() {
        let previousEngine = VoicePreferences.transcriptionEngine
        defer { VoicePreferences.transcriptionEngine = previousEngine }

        VoicePreferences.isProofreadBeforeInsertEnabled = true

        for engine in TranscriptionEngine.allCases {
            VoicePreferences.transcriptionEngine = engine
            let snapshot = VoiceSessionSnapshotFactory.make(
                bundleIdentifier: "com.test",
                processIdentifier: 1,
                generation: SessionGeneration(rawValue: 1)
            )
            XCTAssertEqual(
                snapshot.correctionProvider.id,
                AITransformCorrector.id(for: .proofread),
                "\(engine) did not select the proofread corrector"
            )
        }
    }

    /// Without a ready on-device model (the usual case on macOS 14 and 15) the mode must not
    /// take the engine's own correctors away.
    func testProofreadModeKeepsTheEngineCorrectorsAsFallbacks() async {
        func snapshot(_ engine: TranscriptionEngine) -> VoiceSessionSnapshot {
            VoiceSessionSnapshotFactory.make(
                bundleIdentifier: "com.test",
                processIdentifier: 1,
                generation: SessionGeneration(rawValue: 1),
                engine: engine
            )
        }

        VoicePreferences.isProofreadBeforeInsertEnabled = false
        let ordinary = snapshot(.localLLM)
        VoicePreferences.isProofreadBeforeInsertEnabled = true
        let proofread = snapshot(.localLLM)

        XCTAssertEqual(
            proofread.correctionFallbackProviderIDs,
            [ordinary.correctionProvider.id] + ordinary.correctionFallbackProviderIDs
        )
        XCTAssertEqual(
            snapshot(.appleSpeech).correctionFallbackProviderIDs, [],
            "The deterministic corrector is the registry's floor and is not listed"
        )

        AIPreferences.isEnabled = true
        let offlineRouter = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: ProofreadMockBackend(isAvailable: false),
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true }
        )
        let engineCorrector = ReadyStubCorrector(id: ordinary.correctionProvider.id)
        let registry = CorrectionProviderRegistry(providers: [
            AITransformCorrector(kind: .proofread, router: offlineRouter),
            engineCorrector,
            DeterministicCorrector()
        ])
        let resolved = await registry.resolveActiveCorrector(
            preferredID: proofread.correctionProvider.id,
            fallbackIDs: proofread.correctionFallbackProviderIDs,
            privacyRoute: proofread.privacyRoute
        )
        XCTAssertEqual(resolved?.descriptor.id, ordinary.correctionProvider.id)
    }

    func testDisablingTheModeRestoresTheOrdinaryCorrector() {
        VoicePreferences.isProofreadBeforeInsertEnabled = false
        let snapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.test",
            processIdentifier: 1,
            generation: SessionGeneration(rawValue: 1)
        )
        XCTAssertNotEqual(snapshot.correctionProvider.id, AITransformCorrector.id(for: .proofread))
    }

    /// On-device only, so it stays permitted under the strictest privacy route.
    func testProofreadCorrectorIsOnDeviceOnly() {
        let corrector = AITransformCorrector(kind: .proofread)
        XCTAssertEqual(corrector.descriptor.privacyRoute, .onDeviceOnly)
        XCTAssertTrue(PrivacyRoute.onDeviceOnly.permits(corrector.descriptor.privacyRoute))
    }

    func testProofreadCorrectorIsRegistered() async {
        let registry = CorrectionProviderRegistry()
        let corrector = await registry.corrector(for: AITransformCorrector.id(for: .proofread))
        XCTAssertNotNil(corrector, "The proofread corrector is not reachable from the registry")
    }

    // MARK: - Superseding the live text

    /// A proofread pass legitimately rewrites text the commit barrier has already sealed —
    /// the one case where replacing sealed text is correct rather than the defect this
    /// subsystem exists to prevent. The session identifies it by provider id.
    func testTransformProvidersAreIdentifiedAsSuperseding() {
        XCTAssertTrue(AITransformCorrector.isTransformProvider(AITransformCorrector.id(for: .proofread)))
        XCTAssertTrue(AITransformCorrector.isTransformProvider(AITransformCorrector.id(for: .rewrite)))

        // Ordinary correctors refine the live text and must stay behind the barrier.
        XCTAssertFalse(AITransformCorrector.isTransformProvider("deterministic.local"))
        XCTAssertFalse(AITransformCorrector.isTransformProvider("apple.foundation-models"))
        XCTAssertFalse(AITransformCorrector.isTransformProvider("ollama.corrector"))
    }

    /// The replacement is bounded by what dictation owns, so even a wholesale rewrite cannot
    /// reach the user's own text.
    func testSupersedingReplacementCannotReachPreexistingText() {
        let reconciler = VoiceTranscriptReconciler()
        let preexisting = "The user wrote this. "
        var document = preexisting

        // Live typing puts a dictation down and seals it.
        let typed = reconciler.reconcile(target: "their going tommorow")
        document += typed.textToInject
        reconciler.commitBoundary()
        XCTAssertEqual(document, preexisting + "their going tommorow")

        // The proofread pass supersedes it wholesale.
        let rollback = reconciler.rollbackAll()
        XCTAssertEqual(
            rollback.eraseCount, "their going tommorow".count,
            "The replacement must cover exactly the dictated text, no more"
        )
        document.removeLast(rollback.eraseCount)
        document += "They're going tomorrow."

        XCTAssertEqual(document, preexisting + "They're going tomorrow.")
        XCTAssertTrue(document.hasPrefix(preexisting), "The replacement reached the user's own text")
    }

    // MARK: - Failure behaviour

    /// The pass is an enhancement. If Apple Intelligence is unavailable or declines, the
    /// user still gets their words — cleaned deterministically, never lost.
    func testCorrectorFallsBackToDeterministicWhenUnavailable() async throws {
        let corrector = AITransformCorrector(kind: .proofread)
        let raw = "um so I need to fix the parser bug today"

        let candidate = try await corrector.correct(
            VoiceFixtures.correctionRequest(raw, deadlineSeconds: 5)
        )

        XCTAssertFalse(candidate.text.isEmpty, "A declined pass must never return nothing")
        for word in ["parser", "bug", "today"] {
            XCTAssertTrue(
                candidate.text.lowercased().contains(word),
                "Fallback lost \"\(word)\": \(candidate.text)"
            )
        }
    }

    /// An expired deadline must return immediately with the words intact, not stall the
    /// insertion waiting on a model.
    func testExpiredDeadlineReturnsTheWordsImmediately() async throws {
        let corrector = AITransformCorrector(kind: .proofread)
        let raw = "deploy the gateway at three"

        let started = Date()
        let candidate = try await corrector.correct(
            VoiceFixtures.correctionRequest(raw, deadlineSeconds: -1)
        )

        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0, "Expired deadline still waited")
        for word in ["deploy", "gateway", "three"] {
            XCTAssertTrue(candidate.text.lowercased().contains(word))
        }
    }

    /// Whatever the pass does, the validator still guards it — protected spans survive.
    func testProtectedSpansSurviveTheProofreadStage() async {
        let raw = "run kubectl apply --no-verify against v2.1.0"
        let spans = ProtectedSpanExtractor.extract(from: raw)
        XCTAssertFalse(spans.isEmpty)

        // A pass that mangles an identifier must be rejected in favour of the raw text.
        let final = await CorrectionPipeline.execute(
            rawTranscript: VoiceFixtures.rawTranscript(raw),
            corrector: StubCorrector(behavior: .returns("run kubectl apply no verify against version 2.1.0")),
            policy: CorrectionPolicy(),
            vocabulary: VocabularySnapshot(),
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )
        XCTAssertEqual(final.text, raw, "A mangled identifier must fall back to the raw transcript")
    }

    // MARK: - Router integration & privacy enforcement

    /// `probe()` delegates to `AITransformRouter.availability()` rather than gating on macOS 26,
    /// so configured on-device backends work on macOS 14 and 15.
    func testProbeUsesRouterAvailabilityWithoutMacOS26Gate() async {
        AIPreferences.isEnabled = true
        VoicePreferences.isProofreadBeforeInsertEnabled = true

        let readyBackend = ProofreadMockBackend(isAvailable: true)
        let readyRouter = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: readyBackend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true }
        )
        let readyStatus = await AITransformCorrector(kind: .proofread, router: readyRouter).probe()
        XCTAssertTrue(readyStatus.isReady, "Expected .ready when router backend is available, got \(readyStatus)")

        let offlineBackend = ProofreadMockBackend(isAvailable: false)
        let offlineRouter = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: offlineBackend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true }
        )
        let offlineStatus = await AITransformCorrector(kind: .proofread, router: offlineRouter).probe()
        XCTAssertEqual(
            offlineStatus,
            .temporarilyUnavailable(retryAfterSeconds: nil, reason: .modelNotFound)
        )
    }

    /// The corrector is labelled on-device only, so a cloud provider mode must neither make it
    /// ready nor receive the transcript, even in an app whose rule allows cloud AI.
    func testCorrectorNeverSendsTranscriptToCloudProvider() async throws {
        AIPreferences.isEnabled = true
        VoicePreferences.isProofreadBeforeInsertEnabled = true

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProofreadCloudTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        ruleStore.setRule(AppRule(aiEgressPolicy: .allowCloud), for: "com.example.cloudok")

        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: "deploy the service now",
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            targetBundleID: "com.example.cloudok"
        )

        for localIsReady in [false, true] {
            let cloudBackend = ProofreadMockBackend(backendID: "mock.cloud", dataLocality: .cloud) { "Cloud: \($0)" }
            let localBackend = ProofreadMockBackend(isAvailable: localIsReady) { "Local: \($0)" }
            let router = AITransformRouter(
                appleBackend: nil,
                embeddedBackend: nil,
                localBackend: localBackend,
                cloudBackend: cloudBackend,
                cloudAvailabilityProvider: { .available },
                providerModeProvider: { .cloudProvider },
                isEnabledProvider: { true },
                secretLedger: RecentSecretFingerprintLedger(),
                appRuleStore: ruleStore
            )
            let corrector = AITransformCorrector(kind: .proofread, router: router)

            let readiness = await corrector.probe()
            XCTAssertEqual(readiness.isReady, localIsReady)

            let candidate = try await corrector.correct(request)
            XCTAssertTrue(cloudBackend.recordedInputs().isEmpty, "The transcript reached a cloud provider")
            if localIsReady {
                XCTAssertEqual(candidate.text, "Local: deploy the service now")
            } else {
                XCTAssertEqual(candidate.providerID, DeterministicCorrector.providerID)
            }
        }
    }

    /// `AITransformCorrector` routes through `AITransformRouter` with `targetBundleID`, enforces
    /// `.blockAI`, aborts remaining chunks on `.egressBlocked`, and falls back to
    /// `DeterministicCorrector`.
    func testCorrectorRespectsBlockAIPolicyAndAbortsMultiChunkEgressBlocked() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProofreadModeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        ruleStore.setRule(AppRule(aiEgressPolicy: .blockAI), for: "com.example.secretapp")

        let localBackend = ProofreadMockBackend(isAvailable: true) { input in
            "Proofread: \(input)"
        }
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: ruleStore
        )
        let corrector = AITransformCorrector(kind: .proofread, router: router)

        let allowedRequest = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: "deploy the service now",
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            targetBundleID: "com.example.allowed"
        )
        let allowedCandidate = try await corrector.correct(allowedRequest)
        XCTAssertEqual(allowedCandidate.providerID, AITransformCorrector.id(for: .proofread))
        XCTAssertEqual(allowedCandidate.text, "Proofread: deploy the service now")
        XCTAssertEqual(localBackend.recordedInputs().count, 1)

        // Multi-chunk transcript aimed at a `.blockAI` app must abort immediately on the first
        // blocked chunk without invoking the backend and fall back to `DeterministicCorrector`.
        let longTranscript = String(
            repeating: "um we should verify the staging cluster health before deploying. ",
            count: 250
        )
        let blockedRequest = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 2),
            rawTranscript: longTranscript,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            targetBundleID: "com.example.secretapp"
        )
        let blockedCandidate = try await corrector.correct(blockedRequest)
        XCTAssertEqual(blockedCandidate.providerID, DeterministicCorrector.providerID)
        XCTAssertEqual(
            localBackend.recordedInputs().count,
            1,
            "Blocked app must never reach the backend"
        )
    }

    /// `CorrectionPipeline.execute` forwards `targetBundleID` into `CorrectionRequest` so
    /// `AITransformCorrector` enforces per-app rules end-to-end.
    func testCorrectionPipelineForwardsTargetBundleIDToCorrector() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProofreadPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        ruleStore.setRule(AppRule(aiEgressPolicy: .blockAI), for: "com.example.blocked")

        let localBackend = ProofreadMockBackend(isAvailable: true) { input in
            "Proofread: \(input)"
        }
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: ruleStore
        )
        let corrector = AITransformCorrector(kind: .proofread, router: router)

        let final = await CorrectionPipeline.execute(
            rawTranscript: VoiceFixtures.rawTranscript("um check the logs today"),
            corrector: corrector,
            policy: CorrectionPolicy(),
            vocabulary: VocabularySnapshot(),
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            targetBundleID: "com.example.blocked"
        )
        XCTAssertEqual(final.correctionCandidate?.providerID, DeterministicCorrector.providerID)
        XCTAssertTrue(localBackend.recordedInputs().isEmpty)
    }
}

private struct ReadyStubCorrector: TranscriptCorrector {
    let descriptor: CorrectionProviderDescriptor

    init(id: String) {
        descriptor = CorrectionProviderDescriptor(
            id: id,
            displayName: "stub",
            modelVersion: "1",
            privacyRoute: .onDeviceOnly,
            supportsStructuredOutput: false
        )
    }

    func probe() async -> ProviderReadiness {
        .ready(ProviderEvidence(
            providerID: descriptor.id,
            modelVersion: "1",
            probeTimestamp: Date(),
            capabilities: []
        ))
    }

    func correct(_ request: CorrectionRequest) async throws -> CorrectionCandidate {
        CorrectionCandidate(
            text: request.rawTranscript,
            providerID: descriptor.id,
            modelVersion: "1",
            promptVersion: "stub"
        )
    }

    func cancel(sessionID _: VoiceSessionID) async {}
}

private final class ProofreadMockBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    let dataLocality: AIDataLocality
    private let isAvailable: Bool
    private let lock = UnfairLock()
    private var receivedInputs: [String] = []
    private let transformHandler: @Sendable (String) -> String

    init(
        backendID: String = "mock.proofread",
        dataLocality: AIDataLocality = .onDevice,
        isAvailable: Bool = true,
        transformHandler: @escaping @Sendable (String) -> String = { $0 }
    ) {
        self.backendID = backendID
        self.dataLocality = dataLocality
        self.isAvailable = isAvailable
        self.transformHandler = transformHandler
    }

    func availability() async -> AIModelAvailability {
        isAvailable ? .available : .unavailable(.localServerUnreachable)
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        lock.withLock { receivedInputs.append(input) }
        return .success(transformHandler(input))
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            self.lock.withLock { self.receivedInputs.append(input) }
            let output = self.transformHandler(input)
            onPartial?(output)
            once.complete(.success(output))
        }
        handle.attach(task)
        return handle
    }

    func recordedInputs() -> [String] {
        lock.withLock { receivedInputs }
    }
}
