import Foundation
import XCTest
@testable import ExpanderEngine

final class PreEgressPrivacyGuardTests: XCTestCase {

    // MARK: - Helpers

    private final class SendableBox<Value: Sendable>: @unchecked Sendable {
        private let lock = UnfairLock()
        private var _value: Value

        init(_ initial: Value) {
            self._value = initial
        }

        var value: Value {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private final class MockBackend: AITransformBackend, @unchecked Sendable {
        let backendID: String
        let dataLocality: AIDataLocality
        private let isAvailable: Bool
        private let lock = UnfairLock()
        private var receivedInputs: [String] = []
        private let transformHandler: @Sendable (String) -> String

        init(
            backendID: String,
            dataLocality: AIDataLocality,
            isAvailable: Bool = true,
            transformHandler: @escaping @Sendable (String) -> String = { "OUT: \($0)" }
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
            record(input)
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
                self.record(input)
                let result = self.transformHandler(input)
                onPartial?(result)
                once.complete(.success(result))
            }
            handle.attach(task)
            return handle
        }

        func recordedInputs() -> [String] {
            lock.withLock { receivedInputs }
        }

        private func record(_ input: String) {
            lock.withLock { receivedInputs.append(input) }
        }
    }

    /// Runs one explicit transform through the router's public streaming entry point, which is
    /// the only router API that carries `sourceAppBundleID` / `sourcePageHost` / `onMetadata`.
    private func runTransform(
        _ router: AITransformRouter,
        input: String,
        sourceAppBundleID: String?,
        sourcePageHost: String? = nil,
        onMetadata: (@Sendable (AITransformRouteMetadata) -> Void)? = nil
    ) async -> Result<String, AITransformError> {
        await withCheckedContinuation { continuation in
            _ = router.transformStreaming(
                kind: .proofread,
                input: input,
                customInstructions: nil,
                sourceAppBundleID: sourceAppBundleID,
                sourcePageHost: sourcePageHost,
                onMetadata: onMetadata,
                onPartial: nil,
                completionQueue: DispatchQueue(label: "PreEgressPrivacyGuardTests.completion"),
                completion: { continuation.resume(returning: $0) }
            )
        }
    }

    private func makeTempDir(prefix: String = "DevTypePrivacyGuard") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - RecentSecretFingerprintLedger

    func testLedgerFindsAnEmbeddedSecretAtEveryOffsetWithoutInventingMatches() {
        let ledger = RecentSecretFingerprintLedger()
        let secrets = ["p\u{e9} word", "aaaa", "correct horse battery staple"]
        secrets.forEach(ledger.record(secret:))
        for secret in secrets {
            for offset in 0..<40 {
                let text = String(repeating: "x", count: offset) + secret + "yz"
                XCTAssertTrue(ledger.containsRecordedSecret(in: text), "offset \(offset)")
            }
            XCTAssertFalse(ledger.containsRecordedSecret(in: "xx" + secret.dropLast() + "!yz"))
        }

        ledger.clear()
        XCTAssertFalse(ledger.containsRecordedSecret(in: "xx" + secrets[0]))
    }

    func testSecretLedgerMatchesRecordedSecretAndClearsOnLock() {
        let clock = SendableBox(Date(timeIntervalSince1970: 1_700_000_000))
        let ledger = RecentSecretFingerprintLedger(ttl: 900, nowProvider: { clock.value })

        ledger.record(secret: "SuperSecretPassphrase99!")
        XCTAssertTrue(ledger.containsRecordedSecret(in: "Please check SuperSecretPassphrase99! now"))
        XCTAssertFalse(ledger.containsRecordedSecret(in: "Unrelated normal sentence"))

        // Short strings (< 4 chars) are ignored to avoid false positives.
        ledger.record(secret: "abc")
        XCTAssertFalse(ledger.containsRecordedSecret(in: "abc def"))

        // Locking / clearing rotates the key and forgets all fingerprints.
        ledger.clear()
        XCTAssertFalse(ledger.containsRecordedSecret(in: "Please check SuperSecretPassphrase99! now"))

        // TTL expiry removes stale secrets.
        ledger.record(secret: "ExpiringTokenValue42")
        XCTAssertTrue(ledger.containsRecordedSecret(in: "ExpiringTokenValue42"))
        clock.value = clock.value.addingTimeInterval(901)
        XCTAssertFalse(ledger.containsRecordedSecret(in: "ExpiringTokenValue42"))
    }

    // MARK: - PreEgressPrivacyGuard Blocking

    func testGuardBlocksRecentTouchIDSecret() {
        let ledger = RecentSecretFingerprintLedger()
        ledger.record(secret: "TouchIDVaultSecret_2026")

        let decision = PreEgressPrivacyGuard.evaluate(
            input: "Here is TouchIDVaultSecret_2026 for staging",
            ledger: ledger
        )
        XCTAssertEqual(decision, .blocked(.recentTouchIDSecret))
    }

    func testGuardBlocksPrivateKeyHeaders() {
        let ledger = RecentSecretFingerprintLedger()
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjE=\n-----END OPENSSH PRIVATE KEY-----"
        XCTAssertEqual(
            PreEgressPrivacyGuard.evaluate(input: pem, ledger: ledger),
            .blocked(.privateKey)
        )
    }

    func testGuardBlocksKnownAPIKeysAndHighEntropyTokens() {
        let ledger = RecentSecretFingerprintLedger()

        XCTAssertEqual(
            PreEgressPrivacyGuard.evaluate(
                input: "Use key sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz123456",
                ledger: ledger
            ),
            .blocked(.highEntropyCredential)
        )
        XCTAssertEqual(
            PreEgressPrivacyGuard.evaluate(
                input: "Token ghp_1234567890abcdefghijklmnopqrstuvwxyz",
                ledger: ledger
            ),
            .blocked(.highEntropyCredential)
        )
        XCTAssertEqual(
            PreEgressPrivacyGuard.evaluate(
                input: "AWS key AKIAIOSFODNN7EXAMPLE",
                ledger: ledger
            ),
            .blocked(.highEntropyCredential)
        )
        XCTAssertEqual(
            PreEgressPrivacyGuard.evaluate(
                input: "JWT eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123def456",
                ledger: ledger
            ),
            .blocked(.highEntropyCredential)
        )
        XCTAssertEqual(
            PreEgressPrivacyGuard.evaluate(
                input: "Secret: k9X!mP2#qR7$vL4@nW8^zB3&yC6*",
                ledger: ledger
            ),
            .blocked(.highEntropyCredential)
        )
    }

    func testGuardAllowsOrdinaryProseAndCodeIdentifiers() {
        let ledger = RecentSecretFingerprintLedger()
        let prose = "Refactor calculateMonthlyRecurringRevenueSummary and update documentation for release."
        guard case .allowed(let context) = PreEgressPrivacyGuard.evaluate(input: prose, ledger: ledger) else {
            XCTFail("Expected ordinary prose and camelCase identifier to be allowed")
            return
        }
        XCTAssertEqual(context.redactedText, prose)
        XCTAssertEqual(context.redactedCount, 0)
    }

    func testGuardBlocksPunctuatedSecrets() {
        let ledger = RecentSecretFingerprintLedger()
        let secrets = [
            "k9X!mP2#qR7$vL4@nW8^zB3&yC6*",
            "Tq7#vK2!pZ9@mX4$wR8%",
            "password=Jf3&dN8*sQ1^hL6@cV0!",
            "\"apiSecret\":\"Wz5~Yb2|Gt8{Mk4}Pr7?\"",
            "(hG4)Ds9;Qa2,Lp6.Xc1<Vn8>",
            "x7#k2!q9$m4@p8%z3^w6&r1*",
            "!Rk8#Tm2$Vb5@Nq9^Lc3&Hz7."
        ]
        for secret in secrets {
            XCTAssertEqual(
                PreEgressPrivacyGuard.evaluate(input: "Please tidy this: \(secret) thanks", ledger: ledger),
                .blocked(.highEntropyCredential),
                secret
            )
        }
    }

    func testGuardBlocksGeneratedPunctuatedPasswords() {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!@#$%^&*-_=+?~")
        var state: UInt64 = 0x5EED
        var blocked = 0
        let total = 500
        for _ in 0..<total {
            let password = String((0..<28).map { _ -> Character in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return alphabet[Int((state >> 33) % UInt64(alphabet.count))]
            })
            if PreEgressPrivacyGuard.containsHighEntropyCredential(in: password) {
                blocked += 1
            }
        }
        XCTAssertGreaterThanOrEqual(blocked, total * 95 / 100)
    }

    func testGuardAllowsPunctuatedProseCodeAndLinks() {
        let ledger = RecentSecretFingerprintLedger()
        let ordinary = [
            "Wait... what?! That's 100% on-device (since v2.0) & it's #1 for us, isn't it?",
            "for(i=0;i<n;i++){x[i]=a[i]*2;}",
            "array[i+1]=Buffer[j-2];",
            "let value: Dictionary<String,Array<Int64>> = [:]",
            "Map<T1,U2,V3,W4,X5>",
            "XCTAssertEqual(results2.count,expected.count);",
            "^\\d{3}-[A-Z]{2}\\.[a-z0-9]+@$",
            "[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+",
            "https://example.com/search?q=Swift6&page=2&sort=Desc#Results",
            "[Guide](https://Example.com/docs/v2/Setup.md?ref=A1)",
            "docs/releases/v1.6.1.md",
            "/Users/someone/Library/Application-Support/DevType2/snippets.json",
            "2026-12-21T14:32:24.351+05:30",
            "v2.0.0-RC1+sha.5114f85a",
            "--max-tokens=4096 --output-format=JSON",
            "id:550e8400-e29b-41d4-a716-446655440000",
            "self.items.map{$0.identifier2}"
        ]
        for text in ordinary {
            guard case .allowed = PreEgressPrivacyGuard.evaluate(input: text, ledger: ledger) else {
                XCTFail("Ordinary text must not be blocked: \(text)")
                continue
            }
        }
    }

    // MARK: - Deterministic Redaction & Restoration

    func testGuardRedactsAndRestoresEmailSSNCardAndPhone() {
        let ledger = RecentSecretFingerprintLedger()
        let input = "Contact alice@example.com or +1 (415) 555-0199, SSN 123-45-6789, card 4532-0151-1283-0366."

        guard case .allowed(let context) = PreEgressPrivacyGuard.evaluate(input: input, ledger: ledger) else {
            XCTFail("Expected PII-bearing text to be redacted rather than blocked")
            return
        }

        XCTAssertEqual(context.redactedCount, 4)
        XCTAssertFalse(context.redactedText.contains("alice@example.com"))
        XCTAssertFalse(context.redactedText.contains("123-45-6789"))
        XCTAssertFalse(context.redactedText.contains("4532-0151-1283-0366"))
        XCTAssertFalse(context.redactedText.contains("555-0199"))
        XCTAssertTrue(context.redactedText.contains("[[DT_EMAIL_1]]"))
        XCTAssertTrue(context.redactedText.contains("[[DT_GOV_ID_1]]"))
        XCTAssertTrue(context.redactedText.contains("[[DT_CARD_1]]"))
        XCTAssertTrue(context.redactedText.contains("[[DT_PHONE_1]]"))

        let restored = context.restore(context.redactedText, isFinal: true)
        XCTAssertEqual(restored.text, input)
        XCTAssertFalse(restored.placeholderIntegrityWarning)
    }

    func testGuardDoesNotRedactLuhnInvalidSixteenDigitNumber() {
        let ledger = RecentSecretFingerprintLedger()
        // 4532-0151-1283-0367 fails Luhn check (valid check digit is 6).
        let input = "Order reference 4532-0151-1283-0367 shipped today."

        guard case .allowed(let context) = PreEgressPrivacyGuard.evaluate(input: input, ledger: ledger) else {
            XCTFail("Expected non-card number to be allowed")
            return
        }
        XCTAssertEqual(context.redactedCount, 0)
        XCTAssertEqual(context.redactedText, input)
    }

    func testGuardDetectsMangledPlaceholderOnRestore() {
        let ledger = RecentSecretFingerprintLedger()
        guard case .allowed(let context) = PreEgressPrivacyGuard.evaluate(
            input: "Email bob@example.com today.",
            ledger: ledger
        ) else {
            XCTFail("Expected email to be scrubbed")
            return
        }
        let restored = context.restore("Email [redacted] today.", isFinal: true)
        XCTAssertTrue(restored.placeholderIntegrityWarning)
    }

    private func redaction(_ input: String) throws -> PreEgressPrivacyGuard.RedactionContext {
        guard case .allowed(let context) = PreEgressPrivacyGuard.evaluate(
            input: input,
            ledger: RecentSecretFingerprintLedger()
        ) else {
            XCTFail("Expected \(input) to be redacted, not blocked")
            throw CancellationError()
        }
        return context
    }

    func testReformattedPlaceholdersAreRestored() throws {
        let context = try redaction("Email bob@example.com or call 415-555-0199.")
        for (email, phone) in [
            ("[DT_EMAIL_1]", "[[dt_phone_1]]"),
            ("DT_EMAIL_1", #"\[\[DT\_PHONE\_1\]\]"#),
            ("{{DT_EMAIL_1}}", "{DT_PHONE_1}"),
            ("【DT_EMAIL_1】", "[[DT_PHONE_1]")
        ] {
            let restored = context.restore("Email \(email) or call \(phone).", isFinal: true)
            XCTAssertEqual(restored.text, "Email bob@example.com or call 415-555-0199.")
            XCTAssertFalse(restored.placeholderIntegrityWarning, email)
        }
    }

    func testRepairDoesNotConfusePlaceholderNumbers() throws {
        let addresses = (1...11).map { "user\($0)@example.com" }
        let context = try redaction(addresses.joined(separator: ", "))
        let output = (1...11).map { "[DT_EMAIL_\($0)]" }.joined(separator: ", ")
        XCTAssertEqual(context.restore(output, isFinal: true).text, addresses.joined(separator: ", "))
    }

    func testUnrecognizablePlaceholderIsReportedAsDamaged() throws {
        let context = try redaction("Email bob@example.com today.")
        for output in ["Email [[DT_EMAIL_7]] today.", "Email [[DT_MAIL]] today.", "Email [[DT_EMAIL]] today.", "Email [[DT_EMAIL_1x]] today."] {
            XCTAssertTrue(context.restore(output, isFinal: true).containsDamagedPlaceholder, output)
        }
        XCTAssertFalse(context.restore("Email him today.", isFinal: true).containsDamagedPlaceholder)
        let echoed = PreEgressPrivacyGuard.placeholderInstruction + " Email [[DT_EMAIL_1]] today."
        XCTAssertTrue(context.restore(echoed, isFinal: true).containsDamagedPlaceholder)
    }

    func testAuthoredTokensThatLookLikePlaceholdersAreLeftAlone() throws {
        let input = "Set DT_EMAIL_HOST and [[DT_EMAIL_1]] for bob@example.com."
        let context = try redaction(input)
        XCTAssertTrue(context.redactedText.contains("[[DT_EMAIL_2]]"))
        let restored = context.restore(context.redactedText, isFinal: true)
        XCTAssertEqual(restored.text, input)
        XCTAssertFalse(restored.placeholderIntegrityWarning)
    }

    func testAuthoredPlaceholderNamesAreNotRepaired() {
        let context = PreEgressPrivacyGuard.RedactionContext(
            redactedText: #"Keep [DT\_EMAIL\_1] beside [[DT_EMAIL_1]]."#,
            redactedCustomInstructions: nil,
            redactedCount: 1,
            placeholderToOriginal: ["[[DT_EMAIL_1]]": "bob@example.com"]
        )
        XCTAssertEqual(
            context.restore(context.redactedText, isFinal: true).text,
            #"Keep [DT\_EMAIL\_1] beside bob@example.com."#
        )
        let instructed = PreEgressPrivacyGuard.RedactionContext(
            redactedText: "Email [[DT_EMAIL_1]].",
            redactedCustomInstructions: "Append the literal identifier DT_EMAIL_1.",
            redactedCount: 1,
            placeholderToOriginal: ["[[DT_EMAIL_1]]": "bob@example.com"]
        )
        XCTAssertEqual(
            instructed.restore("Email [[DT_EMAIL_1]]. DT_EMAIL_1", isFinal: true).text,
            "Email bob@example.com. DT_EMAIL_1"
        )
    }

    func testPartialHoldsBackAnUnfinishedPlaceholder() throws {
        let context = try redaction("Email bob@example.com today.")
        XCTAssertEqual(context.restore("Email [[DT_EM", isFinal: false).text, "Email ")
        XCTAssertEqual(context.restore("Email [[DT_EMAIL_1]] to", isFinal: false).text, "Email bob@example.com to")
        XCTAssertEqual(context.restore("See [[Wiki", isFinal: false).text, "See [[Wiki")
    }

    // MARK: - Router Integration (Cloud Redaction, Blocking, App Policy & Fallback)

    func testRouterScrubsBeforeCloudBackendAndRestoresAfter() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloudBackend = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let ledger = RecentSecretFingerprintLedger()
        let router = AITransformRouter(
            appleBackend: cloudBackend,
            embeddedBackend: nil,
            localBackend: MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: false),
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { true },
            secretLedger: ledger,
            appRuleStore: ruleStore
        )

        let metadataBox = SendableBox<AITransformRouteMetadata?>(nil)
        let result = await runTransform(
            router,
            input: "Reply to alice@example.com",
            sourceAppBundleID: "com.apple.Notes",
            onMetadata: { metadata in
                metadataBox.value = metadata
            }
        )
        let output = try result.get()

        let cloudInputs = await cloudBackend.recordedInputs()
        XCTAssertEqual(cloudInputs.count, 1)
        XCTAssertFalse(cloudInputs[0].contains("alice@example.com"))
        XCTAssertTrue(cloudInputs[0].contains("[[DT_EMAIL_1]]"))
        XCTAssertEqual(output, "OUT: Reply to alice@example.com")
        XCTAssertEqual(metadataBox.value?.locality, .cloud)
        XCTAssertEqual(metadataBox.value?.redactedItemCount, 1)
        XCTAssertEqual(metadataBox.value?.placeholderIntegrityWarning, false)
    }

    /// Direct delivery passes no `onMetadata`, so nobody would see the integrity warning.
    func testDamagedPlaceholderIsNotDeliveredWithoutAnObserver() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))

        for (answer, delivered) in [
            ("Write to [[DT_EMAIL_9]].", nil),
            ("Write to [redacted].", nil),
            ("Write to [DT_EMAIL_1].", "Write to alice@example.com."),
            ("Write to [[DT_EMAIL_1]].", "Write to alice@example.com.")
        ] as [(String, String?)] {
            let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud) { _ in answer }
            let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: false)
            let router = cloudModeRouter(cloud: cloud, local: local, rules: rules, page: nil)
            let input = "write to alice@example.com."

            let direct = await runTransform(router, input: input, sourceAppBundleID: "com.apple.Notes")
            XCTAssertEqual(direct, delivered.map { .success($0) } ?? .failure(.unexpectedRewrite), answer)

            let warned = SendableBox(false)
            let previewed = await runTransform(
                router,
                input: input,
                sourceAppBundleID: "com.apple.Notes",
                onMetadata: { if $0.placeholderIntegrityWarning { warned.value = true } }
            )
            XCTAssertNoThrow(try previewed.get(), "The preview shows the text with a warning")
            XCTAssertEqual(warned.value, delivered == nil, answer)
        }

        // Text without private values is never checked.
        let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud) { _ in "Set [[DT_EMAIL_1]]." }
        let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: false)
        let router = cloudModeRouter(cloud: cloud, local: local, rules: rules, page: nil)
        let plain = await runTransform(router, input: "set [[DT_EMAIL_1]].", sourceAppBundleID: "com.apple.Notes")
        XCTAssertEqual(plain, .success("Set [[DT_EMAIL_1]]."))
    }

    func testSummaryMayLeaveOutARedactedValue() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud) { _ in "Alice wants a call." }
        let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: false)
        let router = cloudModeRouter(cloud: cloud, local: local, rules: rules, page: nil)
        let result = await router.transform(kind: .condense, input: "Alice (alice@example.com) would like a call.")
        XCTAssertEqual(result, .success("Alice wants a call."))
    }

    func testRouterBlocksCloudWhenTouchIDSecretPresent() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloudBackend = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
        let ledger = RecentSecretFingerprintLedger()
        ledger.record(secret: "VaultSecretValue_98765")
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let router = AITransformRouter(
            appleBackend: cloudBackend,
            embeddedBackend: nil,
            localBackend: MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: false),
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { true },
            secretLedger: ledger,
            appRuleStore: ruleStore
        )

        let result = await runTransform(
            router,
            input: "Use VaultSecretValue_98765",
            sourceAppBundleID: "com.apple.Notes"
        )
        guard case .failure(let error) = result else {
            XCTFail("Expected egressBlocked(.recentTouchIDSecret) but transform succeeded")
            return
        }
        XCTAssertEqual(error, .egressBlocked(.recentTouchIDSecret))

        let cloudInputs = await cloudBackend.recordedInputs()
        XCTAssertTrue(cloudInputs.isEmpty, "Cloud backend must never receive blocked secret text")
    }

    func testRouterFallsBackToOnDeviceForLocalOnlyPasswordManagerApp() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloudBackend = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
        let localBackend = MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: true)
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let router = AITransformRouter(
            appleBackend: cloudBackend,
            embeddedBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { true },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: ruleStore
        )

        let metadataBox = SendableBox<AITransformRouteMetadata?>(nil)
        let result = await runTransform(
            router,
            input: "alice@example.com note",
            sourceAppBundleID: "com.1password.1password",
            onMetadata: { metadata in
                metadataBox.value = metadata
            }
        )
        let output = try result.get()

        let cloudInputs = await cloudBackend.recordedInputs()
        let localInputs = await localBackend.recordedInputs()
        XCTAssertTrue(cloudInputs.isEmpty, "Cloud backend must not be called for local-only password manager")
        XCTAssertEqual(localInputs, ["alice@example.com note"])
        XCTAssertEqual(output, "OUT: alice@example.com note")
        XCTAssertEqual(metadataBox.value?.locality, .onDevice)
        XCTAssertEqual(metadataBox.value?.didFallbackToOnDevice, true)
        XCTAssertEqual(metadataBox.value?.redactedItemCount, 0)
    }

    func testRouterThrowsAppPolicyLocalOnlyWhenNoOnDeviceFallbackAvailable() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cloudBackend = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
        let localBackend = MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: false)
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let router = AITransformRouter(
            appleBackend: cloudBackend,
            embeddedBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { true },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: ruleStore
        )

        let result = await runTransform(
            router,
            input: "Check balance",
            sourceAppBundleID: "com.apple.Safari",
            sourcePageHost: "secure.chase.com"
        )
        guard case .failure(let error) = result else {
            XCTFail("Expected egressBlocked(.appPolicyLocalOnly) but transform succeeded")
            return
        }
        XCTAssertEqual(error, .egressBlocked(.appPolicyLocalOnly))

        let cloudInputs = await cloudBackend.recordedInputs()
        XCTAssertTrue(cloudInputs.isEmpty)
    }

    func testRouterBlocksAllAIForBlockAIPolicy() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let localBackend = MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: true)
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        ruleStore.setRule(AppRule(aiEgressPolicy: .blockAI), for: "com.example.secretapp")

        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: ruleStore
        )

        let result = await runTransform(
            router,
            input: "Hello world",
            sourceAppBundleID: "com.example.secretapp"
        )
        guard case .failure(let error) = result else {
            XCTFail("Expected egressBlocked(.appPolicyBlocked) but transform succeeded")
            return
        }
        XCTAssertEqual(error, .egressBlocked(.appPolicyBlocked))

        let localInputs = await localBackend.recordedInputs()
        XCTAssertTrue(localInputs.isEmpty)
    }

    // MARK: - Site rule through the real request path (caller passes no page)

    private func cloudModeRouter(
        cloud: MockBackend,
        local: MockBackend,
        rules: AppRuleStore,
        page: String?,
        sourceContextReader: AppSourceContextReader = .none
    ) -> AITransformRouter {
        AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: local,
            cloudBackend: cloud,
            cloudAvailabilityProvider: { .available },
            providerModeProvider: { .cloudProvider },
            isEnabledProvider: { true },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: rules,
            pageHostResolver: AISourcePageHostResolver(
                cached: { _ in AISourcePageHostResolver.host(ofPage: page) },
                live: { _ in AISourcePageHostResolver.host(ofPage: page) }
            ),
            sourceContextReader: sourceContextReader
        )
    }

    func testCloudRequestFromBankingPageStaysOnDeviceWithoutCallerNamingThePage() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let safari = "com.apple.Safari"

        for page in ["https://secure.chase.com/accounts", "mychart.example.org/visits"] {
            let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
            let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice)
            let router = cloudModeRouter(cloud: cloud, local: local, rules: rules, page: page)
            let result = await runTransform(router, input: "Check my balance", sourceAppBundleID: safari)
            XCTAssertEqual(try result.get(), "OUT: Check my balance")
            let cloudInputs = await cloud.recordedInputs()
            XCTAssertTrue(cloudInputs.isEmpty, "\(page) must not reach a cloud provider")
            XCTAssertEqual(router.resolvedDataLocality(appBundleID: safari), .onDevice, "The badge must agree")
        }
    }

    func testCloudRequestFromOrdinaryOrExplicitlyAllowedPageStillUsesCloud() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        rules.setRule(AppRule(aiEgressPolicy: .allowCloud), for: "com.google.Chrome")

        for (app, page) in [
            ("com.apple.Safari", "https://notchase.com/"),
            ("com.google.Chrome", "https://secure.chase.com/")
        ] {
            let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
            let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice)
            let router = cloudModeRouter(cloud: cloud, local: local, rules: rules, page: page)
            _ = try await runTransform(router, input: "Hello there", sourceAppBundleID: app).get()
            let cloudInputs = await cloud.recordedInputs()
            XCTAssertEqual(cloudInputs, ["Hello there"], "\(app) on \(page)")
        }
    }

    func testCurrentPageURLFollowsTheOpenPageAndFallsBackToTheCache() {
        var live: BrowserURLBridge.QueryResult = .url("https://secure.chase.com/")
        let bridge = BrowserURLBridge(
            axURLResolver: { _, _ in live },
            processIDProvider: { _ in 4_242 }
        )
        bridge.storeURL("https://news.example.com/", for: BrowserURLCacheKey(processID: 4_242, windowTitle: "News"))

        XCTAssertEqual(bridge.currentPageURL(for: "com.apple.Safari", timeout: 5), "https://secure.chase.com/")
        live = .failed("not readable")
        XCTAssertEqual(bridge.currentPageURL(for: "com.apple.Safari", timeout: 5), "https://news.example.com/")
        XCTAssertNil(bridge.currentPageURL(for: "com.apple.Notes", timeout: 5))
    }

    func testSharedRouterLooksUpTheBrowserPage() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/ExpanderEngine/AI/AITransformRouter.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            source.contains("self.pageHostResolver = .browser"),
            "The production router must look up the page; its test initializer defaults to no lookup."
        )
        XCTAssertTrue(
            source.contains("self.sourceContextReader = .system"),
            "The production router must look up the page and window for site and window rules."
        )
    }

    // MARK: - Site and window rules that set an AI policy

    private func contextReader(title: String?, url: String?) -> AppSourceContextReader {
        AppSourceContextReader(
            cached: { _ in AppSourceContext(windowTitle: title, browserURL: url) },
            live: { _ in AppSourceContext(windowTitle: title, browserURL: url) }
        )
    }

    func testSiteRuleBlocksAIOnThatSiteAndWhenThePageIsUnknown() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        XCTAssertTrue(rules.upsertContextRule(
            AppContextRule(urlPattern: "mail.example.com/work/*", rule: AppRule(aiEgressPolicy: .blockAI))
        ))
        let chrome = "com.google.Chrome"

        let blockedPages: [String?] = ["https://mail.example.com/work/inbox", nil]
        for page in blockedPages {
            let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
            let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice)
            let router = cloudModeRouter(
                cloud: cloud, local: local, rules: rules, page: page,
                sourceContextReader: contextReader(title: "Tab", url: page)
            )
            let result = await runTransform(router, input: "Quarterly numbers", sourceAppBundleID: chrome)
            XCTAssertEqual(result, .failure(.egressBlocked(.appPolicyBlocked)))
            let proactive = await router.completeProactively(
                context: ProactiveCompletionContext(
                    typedTail: "Please review ", effectivePrefix: "Please review ", bundleID: chrome
                )
            )
            XCTAssertEqual(proactive, .failure(.egressBlocked(.appPolicyBlocked)))
            XCTAssertEqual(router.resolvedDataLocality(appBundleID: chrome), .onDevice)
            let cloudInputs = await cloud.recordedInputs()
            let localInputs = await local.recordedInputs()
            XCTAssertTrue(cloudInputs.isEmpty)
            XCTAssertTrue(localInputs.isEmpty)
        }

        let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
        let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice)
        let page = "https://mail.example.com/home"
        let router = cloudModeRouter(
            cloud: cloud, local: local, rules: rules, page: page,
            sourceContextReader: contextReader(title: "Tab", url: page)
        )
        _ = try await runTransform(router, input: "Lunch plans", sourceAppBundleID: chrome).get()
        let cloudInputs = await cloud.recordedInputs()
        XCTAssertEqual(cloudInputs.count, 1, "Other pages keep the configured provider")
    }

    func testWindowTitleRuleKeepsTextOnDevice() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        XCTAssertTrue(rules.upsertContextRule(
            AppContextRule(
                bundleID: "com.apple.Notes",
                windowTitlePattern: "Payroll",
                rule: AppRule(aiEgressPolicy: .localOnly)
            )
        ))
        let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
        let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice)
        let router = cloudModeRouter(
            cloud: cloud, local: local, rules: rules, page: nil,
            sourceContextReader: contextReader(title: "Payroll 2026", url: nil)
        )
        _ = try await runTransform(router, input: "Check this", sourceAppBundleID: "com.apple.Notes").get()
        let cloudInputs = await cloud.recordedInputs()
        let localInputs = await local.recordedInputs()
        XCTAssertTrue(cloudInputs.isEmpty)
        XCTAssertEqual(localInputs, ["Check this"])
    }

    func testAIPolicyUsesStrictestRuleThatCouldApply() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let safari = "com.apple.Safari"
        XCTAssertTrue(rules.upsertContextRule(
            AppContextRule(urlPattern: "open.example.com", rule: AppRule(aiEgressPolicy: .allowCloud))
        ))
        rules.setRule(AppRule(aiEgressPolicy: .localOnly), for: safari)
        XCTAssertEqual(rules.resolvedAIEgressPolicy(for: safari), .localOnly)
        XCTAssertEqual(
            rules.resolvedAIEgressPolicy(for: safari, browserURL: "https://open.example.com/x"),
            .allowCloud
        )
        // A host is enough for a host rule, but not for a rule about one path.
        XCTAssertEqual(rules.resolvedAIEgressPolicy(for: safari, pageHost: "open.example.com"), .allowCloud)
        XCTAssertTrue(rules.upsertContextRule(
            AppContextRule(
                bundleID: safari, urlPattern: "open.example.com/hr/*", rule: AppRule(aiEgressPolicy: .blockAI)
            )
        ))
        XCTAssertEqual(rules.resolvedAIEgressPolicy(for: safari, pageHost: "open.example.com"), .blockAI)
        XCTAssertEqual(rules.resolvedAIEgressPolicy(for: safari, pageHost: "other.example.com"), .localOnly)
        XCTAssertFalse(rules.hasAIEgressContextRules(for: "com.apple.Notes"))
    }

    func testProactiveCompletionHonorsBlockAIAndNeverUsesCloud() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        rules.setRule(AppRule(aiEgressPolicy: .blockAI), for: "com.example.blocked")
        let cloud = MockBackend(backendID: "mock.cloud", dataLocality: .cloud)
        let local = MockBackend(backendID: "mock.local", dataLocality: .onDevice)
        let router = cloudModeRouter(cloud: cloud, local: local, rules: rules, page: nil)
        func context(_ app: String) -> ProactiveCompletionContext {
            ProactiveCompletionContext(typedTail: "Please review ", effectivePrefix: "Please review ", bundleID: app)
        }

        let blocked = await router.completeProactively(context: context("com.example.blocked"))
        XCTAssertEqual(blocked, .failure(.egressBlocked(.appPolicyBlocked)))
        let viaCloud = await router.completeProactively(
            context: context("com.apple.Notes"),
            providerModeOverride: .cloudProvider
        )
        XCTAssertEqual(viaCloud, .failure(.egressBlocked(.appPolicyLocalOnly)))

        let cloudInputs = await cloud.recordedInputs()
        let localInputs = await local.recordedInputs()
        XCTAssertTrue(cloudInputs.isEmpty)
        XCTAssertTrue(localInputs.isEmpty)
    }
}
