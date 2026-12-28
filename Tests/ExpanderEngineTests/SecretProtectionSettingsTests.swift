import LocalAuthentication
import XCTest
@testable import ExpanderEngine

/// Set-up hints, "ask every time", the clipboard time, and the small policies beside them.
final class SecretProtectionSettingsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "devtype.tests.secrets.settings.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: - Set-up hints

    func testSetupHintNamesTheOneStepThatHelps() {
        let cases: [(LAError.Code?, LAError.Code?, BiometricGate.SetupHint)] = [
            (nil, nil, .none),
            (.biometryNotEnrolled, nil, .enrollBiometry("Touch ID")),
            (.biometryLockout, nil, .biometryLockedOut),
            (.biometryNotPaired, nil, .reconnectSensor),
            (.biometryDisconnected, nil, .reconnectSensor),
            (.biometryNotAvailable, nil, .none),
            // Without a login password no finger can be enrolled, so that comes first.
            (.biometryNotEnrolled, .passcodeNotSet, .setLoginPassword),
            (.passcodeNotSet, .passcodeNotSet, .setLoginPassword)
        ]
        for (biometry, owner, expected) in cases {
            XCTAssertEqual(
                BiometricGate.setupHint(biometryError: biometry, ownerError: owner, name: "Touch ID"),
                expected
            )
        }
        XCTAssertTrue(BiometricGate.SetupHint.setLoginPassword.opensSystemSettings)
        XCTAssertTrue(BiometricGate.SetupHint.enrollBiometry("Touch ID").opensSystemSettings)
        XCTAssertFalse(BiometricGate.SetupHint.biometryLockedOut.opensSystemSettings)
        XCTAssertFalse(BiometricGate.SetupHint.none.opensSystemSettings)
    }

    func testProtectionSetupChangeNotifiesOnceAndKeepsTheStandingCheck() {
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized])
        let gate = BiometricGate(authenticator: stub, clock: { self.now }, defaults: defaults)
        XCTAssertTrue(gate.notifyIfProtectionSetupChanged(), "the first look has nothing to compare with")
        gate.authorize(reason: "copy") { _ in }

        var states: [BiometricGate.LockState] = []
        _ = gate.addStateObserver { states.append($0) }
        XCTAssertFalse(gate.notifyIfProtectionSetupChanged())
        XCTAssertTrue(states.isEmpty)

        stub.stubbedSetupHint = .biometryLockedOut
        XCTAssertTrue(gate.notifyIfProtectionSetupChanged())
        XCTAssertEqual(states, [.unlocked(expiresAt: now.addingTimeInterval(BiometricGate.reuseWindow))])
    }

    // MARK: - Ask every time

    func testAskEveryTimePromptsForEachReadAndNeverReportsUnlocked() {
        SecretPreferences.setAsksEveryTime(true, defaults: defaults)
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized])
        var scheduled: [(delay: TimeInterval, work: () -> Void)] = []
        let gate = BiometricGate(
            authenticator: stub,
            clock: { self.now },
            defaults: defaults,
            scheduleConceal: { scheduled.append(($0, $1)) }
        )
        var states: [BiometricGate.LockState] = []
        _ = gate.addStateObserver { states.append($0) }

        gate.authorize(reason: "first") { _ in }
        gate.authorize(reason: "second") { _ in }

        XCTAssertEqual(stub.evaluateCount, 2)
        XCTAssertEqual(gate.lockState(defaults: defaults), .locked)
        XCTAssertTrue(states.isEmpty, "a notification here would conceal the value just revealed")

        // What was revealed still gets concealed, and only by the newest check.
        XCTAssertEqual(scheduled.map(\.delay), [BiometricGate.reuseWindow, BiometricGate.reuseWindow])
        scheduled[0].work()
        XCTAssertTrue(states.isEmpty)
        scheduled[1].work()
        XCTAssertEqual(states, [.locked])
    }

    func testOnlyNoneOrTheStandardReuseWindowIsHonoured() {
        for (provided, expected) in [
            (0, 0), (BiometricGate.reuseWindow, BiometricGate.reuseWindow),
            (86_400, BiometricGate.reuseWindow), (.infinity, BiometricGate.reuseWindow),
            (-1, BiometricGate.reuseWindow)
        ] as [(TimeInterval, TimeInterval)] {
            XCTAssertEqual(BiometricGate.sanitizedReuseWindow(provided), expected)
        }
    }

    // MARK: - Settings that weaken protection need a check

    func testClipboardTimeAcceptsOnlyOfferedValues() {
        XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 90)
        for stray in [-1, 0, 45, 86_400] {
            defaults.set(stray, forKey: SecretPreferences.clipboardClearSecondsKey)
            XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 90)
        }
        SecretPreferences.setClipboardClearSeconds(45, defaults: defaults)
        XCTAssertNotEqual(defaults.integer(forKey: SecretPreferences.clipboardClearSecondsKey), 45)
    }

    func testShorterClipboardTimeAppliesAtOnceAndLongerNeedsAuthentication() {
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"), outcomes: [.cancelled, .authorized]
        )
        let gate = BiometricGate(authenticator: stub, defaults: defaults)

        SecretPreferences.requestClipboardClearSeconds(15, defaults: defaults, gate: gate) { _ in }
        XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 15)
        XCTAssertEqual(stub.evaluateCount, 0)

        SecretPreferences.requestClipboardClearSeconds(180, defaults: defaults, gate: gate) { _ in }
        XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 15)
        SecretPreferences.requestClipboardClearSeconds(180, defaults: defaults, gate: gate) { _ in }
        XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 180)
        XCTAssertEqual(stub.evaluateCount, 2)
    }

    func testTurningOffAskEveryTimeNeedsAuthentication() {
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"), outcomes: [.cancelled, .authorized]
        )
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        SecretPreferences.requestAsksEveryTime(true, defaults: defaults, gate: gate) { _ in }
        XCTAssertTrue(SecretPreferences.asksEveryTime(defaults: defaults))
        XCTAssertEqual(stub.evaluateCount, 0)

        SecretPreferences.requestAsksEveryTime(false, defaults: defaults, gate: gate) { _ in }
        XCTAssertTrue(SecretPreferences.asksEveryTime(defaults: defaults))
        SecretPreferences.requestAsksEveryTime(false, defaults: defaults, gate: gate) { _ in }
        XCTAssertFalse(SecretPreferences.asksEveryTime(defaults: defaults))
    }

    func testLooseningIsFreeWhenSecretsAreNotGatedAtAll() {
        SecretPreferences.setRequireBiometry(false, defaults: defaults)
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.cancelled])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        SecretPreferences.requestClipboardClearSeconds(180, defaults: defaults, gate: gate) { _ in }
        XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 180)
        XCTAssertEqual(stub.evaluateCount, 0)
    }

    // MARK: - System Settings panes

    func testPaneOpenerTriesTheFallbackOnlyWhenTheFirstURLIsRefused() {
        for pane in SystemSettingsPane.allCases {
            XCTAssertEqual(pane.urls.count, 2)
            XCTAssertTrue(pane.urls.allSatisfy { $0.scheme == "x-apple.systempreferences" })

            var opened: [URL] = []
            XCTAssertTrue(SystemSettingsPaneOpener(openURL: { opened.append($0); return true }).open(pane))
            XCTAssertEqual(opened, [pane.urls[0]])

            opened = []
            XCTAssertFalse(SystemSettingsPaneOpener(openURL: { opened.append($0); return false }).open(pane))
            XCTAssertEqual(opened, pane.urls)
        }
    }

    // MARK: - API keys

    func testOnlyARejectedKeyIsThrownAway() {
        XCTAssertEqual(APIKeyValidationResult.valid(modelName: "m").saveDisposition, .save)
        XCTAssertEqual(APIKeyValidationResult.rateLimited.saveDisposition, .saveUnverified)
        XCTAssertEqual(APIKeyValidationResult.quotaExhausted.saveDisposition, .saveUnverified)
        XCTAssertEqual(APIKeyValidationResult.networkError(reason: "offline").saveDisposition, .saveUnverified)
        XCTAssertEqual(APIKeyValidationResult.invalidKey(reason: "no").saveDisposition, .reject)
    }

    func testEveryProviderHasASecureKeyPage() {
        for provider in CloudAIProvider.allCases {
            XCTAssertEqual(provider.apiKeyPageURL?.scheme, "https", provider.rawValue)
        }
    }

    // MARK: - Passphrase strength

    func testPassphraseStrength() {
        let cases: [(String, PassphraseStrength)] = [
            ("", .tooShort),
            ("short", .tooShort),
            ("          ", .tooShort),
            ("password123", .weak),
            ("aaaaaaaaaaaaaaaa", .weak),
            ("abcdefghijklmnop", .weak),
            ("1234567890123456", .weak),
            ("kx9vmq2t", .weak),
            ("correct-horse", .fair),
            ("disable-clears", .fair),
            ("orbit candle fern tuba", .strong),
            ("correct-horse-battery", .strong)
        ]
        for (passphrase, expected) in cases {
            XCTAssertEqual(PassphraseStrength.evaluate(passphrase, minimumLength: 8), expected, passphrase)
        }
    }

    func testStrengthIsNotFooledByRunsAroundRealWords() {
        XCTAssertEqual(PassphraseStrength.effectiveLength(of: "aaa"), 1)
        XCTAssertEqual(PassphraseStrength.effectiveLength(of: "abcd"), 2)
        XCTAssertEqual(PassphraseStrength.effectiveLength(of: "a1b2"), 4)
    }
}
