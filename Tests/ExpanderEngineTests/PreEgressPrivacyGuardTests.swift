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

    private actor MockBackend: AITransformBackend {
        nonisolated let backendID: String
        nonisolated let dataLocality: AIDataLocality
        private let isAvailable: Bool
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

        func transform(
            _ text: String,
            kind: AITransformKind,
            customInstructions: String?,
            tone: AITone?,
            outputMode: AIOutputMode
        ) async throws -> String {
            receivedInputs.append(text)
            return transformHandler(text)
        }

        func transformStreaming(
            _ text: String,
            kind: AITransformKind,
            customInstructions: String?,
            tone: AITone?,
            outputMode: AIOutputMode,
            onPartial: @Sendable (String) -> Void
        ) async throws -> String {
            receivedInputs.append(text)
            let result = transformHandler(text)
            onPartial(result)
            return result
        }

        func recordedInputs() -> [String] {
            receivedInputs
        }
    }

    private func makeTempDir(prefix: String = "DevTypePrivacyGuard") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - RecentSecretFingerprintLedger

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
        let output = try await router.transformStreaming(
            "Reply to alice@example.com",
            kind: .proofread,
            customInstructions: nil,
            tone: nil,
            outputMode: .preview,
            sourceAppBundleID: "com.apple.Notes",
            onMetadata: { metadata in
                metadataBox.value = metadata
            },
            onPartial: { _ in }
        )

        let cloudInputs = await cloudBackend.recordedInputs()
        XCTAssertEqual(cloudInputs.count, 1)
        XCTAssertFalse(cloudInputs[0].contains("alice@example.com"))
        XCTAssertTrue(cloudInputs[0].contains("[[DT_EMAIL_1]]"))
        XCTAssertEqual(output, "OUT: Reply to alice@example.com")
        XCTAssertEqual(metadataBox.value?.locality, .cloud)
        XCTAssertEqual(metadataBox.value?.redactedItemCount, 1)
        XCTAssertEqual(metadataBox.value?.placeholderIntegrityWarning, false)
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

        do {
            _ = try await router.transform(
                "Use VaultSecretValue_98765",
                kind: .proofread,
                customInstructions: nil,
                tone: nil,
                outputMode: .preview,
                sourceAppBundleID: "com.apple.Notes"
            )
            XCTFail("Expected egressBlocked(.recentTouchIDSecret)")
        } catch let error as AITransformError {
            XCTAssertEqual(error, .egressBlocked(.recentTouchIDSecret))
        }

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
        let output = try await router.transformStreaming(
            "alice@example.com note",
            kind: .proofread,
            customInstructions: nil,
            tone: nil,
            outputMode: .preview,
            sourceAppBundleID: "com.1password.1password",
            onMetadata: { metadata in
                metadataBox.value = metadata
            },
            onPartial: { _ in }
        )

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

        do {
            _ = try await router.transform(
                "Check balance",
                kind: .proofread,
                customInstructions: nil,
                tone: nil,
                outputMode: .preview,
                sourceAppBundleID: "com.apple.Safari",
                sourcePageHost: "secure.chase.com"
            )
            XCTFail("Expected egressBlocked(.appPolicyLocalOnly)")
        } catch let error as AITransformError {
            XCTAssertEqual(error, .egressBlocked(.appPolicyLocalOnly))
        }

        let cloudInputs = await cloudBackend.recordedInputs()
        XCTAssertTrue(cloudInputs.isEmpty)
    }

    func testRouterBlocksAllAIForBlockAIPolicy() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let localBackend = MockBackend(backendID: "mock.local", dataLocality: .onDevice, isAvailable: true)
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        ruleStore.setAIEgressPolicy(.blockAI, for: "com.example.secretapp")

        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true },
            secretLedger: RecentSecretFingerprintLedger(),
            appRuleStore: ruleStore
        )

        do {
            _ = try await router.transform(
                "Hello world",
                kind: .proofread,
                customInstructions: nil,
                tone: nil,
                outputMode: .preview,
                sourceAppBundleID: "com.example.secretapp"
            )
            XCTFail("Expected egressBlocked(.appPolicyBlocked)")
        } catch let error as AITransformError {
            XCTAssertEqual(error, .egressBlocked(.appPolicyBlocked))
        }

        let localInputs = await localBackend.recordedInputs()
        XCTAssertTrue(localInputs.isEmpty)
    }
}
