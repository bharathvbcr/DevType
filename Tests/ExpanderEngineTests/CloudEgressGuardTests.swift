import Foundation
import XCTest
@testable import ExpanderEngine

final class CloudEgressGuardTests: XCTestCase {

    // MARK: - RecentSecretFingerprintLedger

    func testSecretLedgerMatchesExactAndSubstringAndPurges() {
        let ledger = RecentSecretFingerprintLedger()
        let secret = "s3cr3t-t0uchID-val-98765"
        ledger.recordSecret(secret)

        XCTAssertTrue(ledger.containsSecret(in: secret))
        XCTAssertTrue(ledger.containsSecret(in: "Please fix this token: \(secret) in prod"))
        XCTAssertFalse(ledger.containsSecret(in: "Completely unrelated text"))

        ledger.purgeAll()
        XCTAssertFalse(ledger.containsSecret(in: secret))
    }

    func testSecretLedgerExpiresAfterTTL() {
        final class Clock: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_000_000)
        }
        let clock = Clock()
        let ledger = RecentSecretFingerprintLedger(ttl: 900, now: { clock.now })
        let secret = "ephemeral-vault-secret-42"
        ledger.recordSecret(secret)

        XCTAssertTrue(ledger.containsSecret(in: secret))

        clock.now = clock.now.addingTimeInterval(899)
        XCTAssertTrue(ledger.containsSecret(in: secret))

        clock.now = clock.now.addingTimeInterval(2)
        XCTAssertFalse(ledger.containsSecret(in: secret))
    }

    func testSecretLedgerIgnoresTooShortSecrets() {
        let ledger = RecentSecretFingerprintLedger()
        ledger.recordSecret("abc")
        XCTAssertFalse(ledger.containsSecret(in: "abc"))
    }

    // MARK: - CloudEgressInspector

    func testInspectorAllowsCleanText() {
        let ledger = RecentSecretFingerprintLedger()
        let verdict = CloudEgressInspector.inspect(
            input: "Rewrite this paragraph to sound more concise and clear.",
            sourceBundleID: "com.apple.Notes",
            secretLedger: ledger
        )
        XCTAssertEqual(verdict, .clean)
    }

    func testInspectorHardBlocksRecentTouchIDSecret() {
        let ledger = RecentSecretFingerprintLedger()
        let secret = "touchid-unlocked-prod-pass-1234"
        ledger.recordSecret(secret)

        let verdict = CloudEgressInspector.inspect(
            input: "Here is the credential \(secret) for staging",
            sourceBundleID: "com.apple.Notes",
            secretLedger: ledger
        )
        XCTAssertEqual(verdict, .hardBlocked(.recentTouchIDSecret))
    }

    func testInspectorHardBlocksPrivateKeyBlock() {
        let ledger = RecentSecretFingerprintLedger()
        let pem = """
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEAtestkeydata
        -----END RSA PRIVATE KEY-----
        """
        let verdict = CloudEgressInspector.inspect(
            input: pem,
            sourceBundleID: "com.apple.Notes",
            secretLedger: ledger
        )
        XCTAssertEqual(verdict, .hardBlocked(.privateKeyBlock))
    }

    func testInspectorFlagsPIIAndCredentialsForConsentAndMasksCleanly() {
        let ledger = RecentSecretFingerprintLedger()
        let input = "Contact alice@example.com with key sk-abcdefghijklmnopqrstuvwxyz123456 and password=supersecretvalue"
        let verdict = CloudEgressInspector.inspect(
            input: input,
            sourceBundleID: "com.apple.Notes",
            secretLedger: ledger
        )

        guard case .requiresConsent(let findings) = verdict else {
            return XCTFail("Expected .requiresConsent, got \(verdict)")
        }

        let categories = Set(findings.map(\.category))
        XCTAssertTrue(categories.contains(.email))
        XCTAssertTrue(categories.contains(.apiKeyOrToken))
        XCTAssertTrue(categories.contains(.credentialAssignment))

        let summary = CloudEgressInspector.diagnosticSummary(verdict: verdict)
        XCTAssertFalse(summary.contains("alice@example.com"))
        XCTAssertFalse(summary.contains("sk-abcdefghijklmnopqrstuvwxyz123456"))

        let masked = CloudEgressInspector.mask(input, findings: findings)
        XCTAssertFalse(masked.contains("alice@example.com"))
        XCTAssertFalse(masked.contains("sk-abcdefghijklmnopqrstuvwxyz123456"))
        XCTAssertFalse(masked.contains("supersecretvalue"))
        XCTAssertTrue(masked.contains("[EMAIL_1]"))
        XCTAssertTrue(masked.contains("[TOKEN_1]"))
        XCTAssertTrue(masked.contains("[CREDENTIAL_1]"))

        XCTAssertEqual(
            CloudEgressInspector.inspect(
                input: masked,
                sourceBundleID: "com.apple.Notes",
                secretLedger: ledger
            ),
            .clean
        )
    }

    // MARK: - AppRuleStore Cloud Egress Policy

    func testAppRuleStoreDefaultSensitiveBlocklistAndModes() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-egress-rules-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = AppRuleStore(fileURL: tempURL)
        XCTAssertEqual(store.cloudEgressMode(), .allExceptBlocked)

        XCTAssertFalse(store.isCloudEgressAllowed(forBundleID: "com.1password.1password"))
        XCTAssertFalse(store.isCloudEgressAllowed(forBundleID: "com.apple.Terminal"))
        XCTAssertTrue(store.isCloudEgressAllowed(forBundleID: "com.apple.Notes"))

        XCTAssertFalse(store.isCloudEgressAllowed(forBundleID: "com.apple.Safari", pageHost: "accounts.google.com"))
        XCTAssertTrue(store.isCloudEgressAllowed(forBundleID: "com.apple.Safari", pageHost: "example.org"))

        store.setCloudEgressAllowed(false, for: "com.apple.Notes")
        XCTAssertFalse(store.isCloudEgressAllowed(forBundleID: "com.apple.Notes"))

        store.setCloudEgressMode(.onlyListed)
        XCTAssertFalse(store.isCloudEgressAllowed(forBundleID: "com.apple.TextEdit"))

        store.setCloudEgressAllowed(true, for: "com.apple.TextEdit")
        XCTAssertTrue(store.isCloudEgressAllowed(forBundleID: "com.apple.TextEdit"))
    }

    func testAppRuleSnapshotBackwardCompatibleDecode() throws {
        let legacyJSON = """
        {
          "version": 1,
          "filterMode": "allExcept",
          "globalInjectionPolicy": { "backend": "auto" },
          "rules": {
            "com.apple.Notes": { "enabled": true }
          }
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let snapshot = try JSONDecoder().decode(AppRuleSnapshot.self, from: data)
        XCTAssertEqual(snapshot.cloudEgressMode, .allExceptBlocked)
        XCTAssertNil(snapshot.rules["com.apple.Notes"]?.cloudEgressAllowed)
    }

    // MARK: - AITransformRouter Pre-Egress Gating

    func testRouterBlocksHardBlockedPayloadsBeforeCloudDispatch() async {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-egress-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = AppRuleStore(fileURL: tempURL)
        let ledger = RecentSecretFingerprintLedger()
        let secret = "super-secret-touchid-token-999"
        ledger.recordSecret(secret)

        let cloudBackend = SpyTransformBackend(backendID: "spy.cloud", dataLocality: .cloud)
        let localBackend = SpyTransformBackend(backendID: "spy.local", dataLocality: .onDevice, available: false)

        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            cloudBackend: cloudBackend,
            appRuleStore: store,
            secretLedger: ledger,
            providerModeProvider: { .automatic }
        )

        let expectation = expectation(description: "hard-blocked completion")
        var received: Result<String, AITransformError>?
        _ = router.transform(
            kind: .proofread,
            input: "Send \(secret) now",
            customInstructions: nil,
            sourceBundleID: "com.apple.Notes",
            egressConsentConfirmed: true,
            forceLocal: false,
            completionQueue: .main
        ) { result in
            received = result
            expectation.fulfill()
        }
        await fulfillment(of: [expectation], timeout: 2.0)

        XCTAssertEqual(received, .failure(.egressBlocked(.recentTouchIDSecret)))
        XCTAssertEqual(cloudBackend.invocationCount, 0)
    }

    func testRouterRequiresConsentBeforeCloudDispatchAndSucceedsAfterMasking() async {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-consent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = AppRuleStore(fileURL: tempURL)
        let ledger = RecentSecretFingerprintLedger()
        let cloudBackend = SpyTransformBackend(backendID: "spy.cloud", dataLocality: .cloud, response: "Polished text")
        let localBackend = SpyTransformBackend(backendID: "spy.local", dataLocality: .onDevice, available: false)

        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            cloudBackend: cloudBackend,
            appRuleStore: store,
            secretLedger: ledger,
            providerModeProvider: { .automatic }
        )

        let input = "Email me at bob@example.com tomorrow."
        let consentExp = expectation(description: "consent required")
        var firstResult: Result<String, AITransformError>?
        _ = router.transform(
            kind: .proofread,
            input: input,
            customInstructions: nil,
            sourceBundleID: "com.apple.Notes",
            egressConsentConfirmed: false,
            forceLocal: false,
            completionQueue: .main
        ) { result in
            firstResult = result
            consentExp.fulfill()
        }
        await fulfillment(of: [consentExp], timeout: 2.0)

        guard case .failure(.egressConsentRequired(let findings)) = firstResult else {
            return XCTFail("Expected .egressConsentRequired, got \(String(describing: firstResult))")
        }
        XCTAssertEqual(cloudBackend.invocationCount, 0)

        let masked = CloudEgressInspector.mask(input, findings: findings)
        let sendExp = expectation(description: "masked send succeeds")
        var secondResult: Result<String, AITransformError>?
        _ = router.transform(
            kind: .proofread,
            input: masked,
            customInstructions: nil,
            sourceBundleID: "com.apple.Notes",
            egressConsentConfirmed: true,
            forceLocal: false,
            completionQueue: .main
        ) { result in
            secondResult = result
            sendExp.fulfill()
        }
        await fulfillment(of: [sendExp], timeout: 2.0)

        XCTAssertEqual(secondResult, .success("Polished text"))
        XCTAssertEqual(cloudBackend.invocationCount, 1)
    }

    func testRouterFallsBackToLocalWhenAppIsBlocked() async {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-fallback-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = AppRuleStore(fileURL: tempURL)
        let ledger = RecentSecretFingerprintLedger()
        let cloudBackend = SpyTransformBackend(backendID: "spy.cloud", dataLocality: .cloud, response: "Cloud result")
        let localBackend = SpyTransformBackend(backendID: "spy.local", dataLocality: .onDevice, available: true, response: "Local result")

        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localBackend,
            cloudBackend: cloudBackend,
            appRuleStore: store,
            secretLedger: ledger,
            providerModeProvider: { .automatic }
        )

        let exp = expectation(description: "local fallback")
        var resultValue: Result<String, AITransformError>?
        _ = router.transform(
            kind: .proofread,
            input: "Hello world",
            customInstructions: nil,
            sourceBundleID: "com.1password.1password",
            egressConsentConfirmed: false,
            forceLocal: false,
            completionQueue: .main
        ) { result in
            resultValue = result
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 2.0)

        XCTAssertEqual(resultValue, .success("Local result"))
        XCTAssertEqual(cloudBackend.invocationCount, 0)
        XCTAssertEqual(localBackend.invocationCount, 1)
    }
}

private final class SpyTransformBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    let dataLocality: AIDataLocality
    private let available: Bool
    private let response: String
    private let lock = NSLock()
    private var _invocationCount = 0

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _invocationCount
    }

    init(
        backendID: String,
        dataLocality: AIDataLocality,
        available: Bool = true,
        response: String = "OK"
    ) {
        self.backendID = backendID
        self.dataLocality = dataLocality
        self.available = available
        self.response = response
    }

    func availability() async -> AIModelAvailability {
        available ? .available : .unavailable(.localServerUnreachable)
    }

    func prewarm(kind _: AITransformKind) async {}

    @discardableResult
    func transform(
        kind _: AITransformKind,
        input _: String,
        customInstructions _: String?,
        after _: AITransformDiscardHandle?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        lock.lock()
        _invocationCount += 1
        lock.unlock()
        completionQueue.async { [response] in
            completion(.success(response))
        }
        return AITransformDiscardHandle()
    }

    @discardableResult
    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after: AITransformDiscardHandle?,
        onPartial _: @escaping @Sendable (String?) -> Void,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: after,
            completionQueue: completionQueue,
            completion: completion
        )
    }
}
