import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

private final class LockedFlagCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

final class SecretSessionLockdownCoordinatorTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "devtype.tests.secret-lockdown.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        return (store, suite)
    }

    private func makeHarness(
        now: @escaping () -> Date
    ) throws -> (
        defaults: UserDefaults,
        suite: String,
        gate: BiometricGate,
        clipboard: SecretClipboard,
        secretBoard: NSPasteboard,
        broker: PasteboardBroker,
        brokerBoard: NSPasteboard,
        ledger: RecentSecretFingerprintLedger,
        vaultLocks: LockedFlagCounter,
        coordinator: SecretSessionLockdownCoordinator
    ) {
        let (defaults, suite) = makeDefaults()
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized, .authorized, .authorized]
        )
        let gate = BiometricGate(authenticator: stub, clock: now, defaults: defaults)
        let clipboard = SecretClipboard(clock: now)
        let secretBoard = NSPasteboard.withUniqueName()
        let broker = PasteboardBroker()
        let brokerBoard = NSPasteboard.withUniqueName()
        let ledger = RecentSecretFingerprintLedger(ttl: 900, nowProvider: { Date() })
        let vaultLocks = LockedFlagCounter()

        let coordinator = SecretSessionLockdownCoordinator(
            biometricGate: gate,
            secretClipboard: clipboard,
            pasteboardBroker: broker,
            fingerprintLedger: ledger,
            pasteboard: secretBoard,
            lockSyncVault: { vaultLocks.increment() }
        )
        return (defaults, suite, gate, clipboard, secretBoard, broker, brokerBoard, ledger, vaultLocks, coordinator)
    }

    private func seedPendingBrokerRestore(
        broker: PasteboardBroker,
        board: NSPasteboard,
        userText: String = "USER-OLD",
        payloadText: String = "PENDING-SNIPPET"
    ) throws {
        board.clearContents()
        board.setString(userText, forType: .string)
        let ticket = try XCTUnwrap(
            broker.publishPayload(
                on: board,
                representations: [(.string, Data(payloadText.utf8))]
            )
        )
        broker.registerPendingTicket(ticket)
    }

    func testPolicyTableMatchesSecurityBoundaries() {
        XCTAssertEqual(
            SecretSessionLockdownCoordinator.policy(for: .appSwitch),
            .init(
                invalidateBiometricGate: true,
                lockSyncVault: false,
                clearFingerprintLedger: false,
                clearSecretClipboard: false,
                clearExpiredSecretClipboard: false,
                restorePendingPasteboard: false
            )
        )
        for reason in [
            SecretSessionLockdownCoordinator.LockdownReason.systemSecurityBoundary,
            .manualLock
        ] {
            XCTAssertEqual(
                SecretSessionLockdownCoordinator.policy(for: reason),
                .init(
                    invalidateBiometricGate: true,
                    lockSyncVault: true,
                    clearFingerprintLedger: true,
                    clearSecretClipboard: true,
                    clearExpiredSecretClipboard: false,
                    restorePendingPasteboard: true
                ),
                "Policy mismatch for \(reason)"
            )
        }
        XCTAssertEqual(
            SecretSessionLockdownCoordinator.policy(for: .systemWake),
            .init(
                invalidateBiometricGate: false,
                lockSyncVault: false,
                clearFingerprintLedger: false,
                clearSecretClipboard: false,
                clearExpiredSecretClipboard: true,
                restorePendingPasteboard: false
            )
        )
        XCTAssertEqual(
            SecretSessionLockdownCoordinator.policy(for: .termination),
            .init(
                invalidateBiometricGate: false,
                lockSyncVault: false,
                clearFingerprintLedger: true,
                clearSecretClipboard: true,
                clearExpiredSecretClipboard: false,
                restorePendingPasteboard: true
            )
        )
    }

    func testAppSwitchInvalidatesBiometricGateOnlyAndPreservesCrossAppPaste() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let harness = try makeHarness(now: { now })
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suite)
            harness.secretBoard.releaseGlobally()
            harness.brokerBoard.releaseGlobally()
        }

        harness.gate.authorize(reason: "copy secret") { _ in }
        harness.ledger.record(secret: "s3cr3t-token")
        _ = harness.clipboard.copy("s3cr3t-token", clearAfter: 90, pasteboard: harness.secretBoard, broker: nil) { _, _ in }
        try seedPendingBrokerRestore(broker: harness.broker, board: harness.brokerBoard)

        harness.coordinator.handle(.appSwitch)

        XCTAssertEqual(harness.gate.lockState(), .locked)
        XCTAssertEqual(harness.vaultLocks.value, 0, "App switch must not lock secrets.syncvault")
        XCTAssertEqual(harness.ledger.activeCount, 1, "App switch must not clear fingerprint ledger")
        XCTAssertTrue(harness.clipboard.hasOutstandingSecret, "App switch must preserve copied secret for cross-app paste")
        XCTAssertEqual(harness.secretBoard.string(forType: .string), "s3cr3t-token")
        XCTAssertEqual(harness.brokerBoard.string(forType: .string), "PENDING-SNIPPET")
    }

    func testSystemSecurityBoundaryAndManualLockClearAllSecretStateWithoutAutoClearToast() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        for reason in [
            SecretSessionLockdownCoordinator.LockdownReason.systemSecurityBoundary,
            .manualLock
        ] {
            let harness = try makeHarness(now: { now })
            defer {
                harness.defaults.removePersistentDomain(forName: harness.suite)
                harness.secretBoard.releaseGlobally()
                harness.brokerBoard.releaseGlobally()
            }

            var observedEvents: [SecretClipboard.Event] = []
            let token = harness.clipboard.addObserver { observedEvents.append($0) }
            defer { harness.clipboard.removeObserver(token) }

            harness.gate.authorize(reason: "copy secret") { _ in }
            harness.ledger.record(secret: "s3cr3t-token")
            _ = harness.clipboard.copy("s3cr3t-token", clearAfter: 90, pasteboard: harness.secretBoard, broker: nil) { _, _ in }
            try seedPendingBrokerRestore(broker: harness.broker, board: harness.brokerBoard)

            if reason == .manualLock {
                harness.coordinator.lock(.manualLock)
            } else {
                harness.coordinator.handle(.systemSecurityBoundary)
            }

            XCTAssertEqual(harness.gate.lockState(), .locked, "\(reason) must invalidate BiometricGate")
            XCTAssertEqual(harness.vaultLocks.value, 1, "\(reason) must lock SecretSyncVault")
            XCTAssertEqual(harness.ledger.activeCount, 0, "\(reason) must clear RecentSecretFingerprintLedger")
            XCTAssertFalse(harness.clipboard.hasOutstandingSecret, "\(reason) must clear SecretClipboard")
            XCTAssertNil(harness.secretBoard.string(forType: .string), "\(reason) must remove secret from pasteboard")
            XCTAssertEqual(
                harness.brokerBoard.string(forType: .string),
                "USER-OLD",
                "\(reason) must restore pending PasteboardBroker state"
            )
            XCTAssertTrue(
                observedEvents.contains(.cleared(.cleared, automatic: false)),
                "\(reason) must clear with automatic: false so no auto-clear toast appears"
            )
            XCTAssertFalse(
                observedEvents.contains(.cleared(.cleared, automatic: true)),
                "\(reason) must never emit an automatic: true clear event"
            )
        }
    }

    func testSystemWakeClearsOnlyExpiredSecretClipboard() throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let harness = try makeHarness(now: { now })
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suite)
            harness.secretBoard.releaseGlobally()
            harness.brokerBoard.releaseGlobally()
        }

        var observedEvents: [SecretClipboard.Event] = []
        let token = harness.clipboard.addObserver { observedEvents.append($0) }
        defer { harness.clipboard.removeObserver(token) }

        harness.gate.authorize(reason: "copy secret") { _ in }
        harness.ledger.record(secret: "wake-secret")
        _ = harness.clipboard.copy("wake-secret", clearAfter: 90, pasteboard: harness.secretBoard, broker: nil) { _, _ in }
        try seedPendingBrokerRestore(broker: harness.broker, board: harness.brokerBoard)

        // Before wall-clock expiry: wake leaves active secret intact.
        now = now.addingTimeInterval(45)
        harness.coordinator.handle(.systemWake)
        XCTAssertTrue(harness.clipboard.hasOutstandingSecret)
        XCTAssertEqual(harness.secretBoard.string(forType: .string), "wake-secret")
        XCTAssertEqual(harness.vaultLocks.value, 0)
        XCTAssertEqual(harness.ledger.activeCount, 1)
        XCTAssertEqual(harness.brokerBoard.string(forType: .string), "PENDING-SNIPPET")

        // After wall-clock expiry: wake clears secret without auto-clear toast or other side effects.
        now = now.addingTimeInterval(50)
        harness.coordinator.handle(.systemWake)
        XCTAssertFalse(harness.clipboard.hasOutstandingSecret)
        XCTAssertNil(harness.secretBoard.string(forType: .string))
        XCTAssertEqual(harness.vaultLocks.value, 0)
        XCTAssertEqual(harness.ledger.activeCount, 1)
        XCTAssertEqual(harness.brokerBoard.string(forType: .string), "PENDING-SNIPPET")
        XCTAssertTrue(observedEvents.contains(.cleared(.cleared, automatic: false)))
        XCTAssertFalse(observedEvents.contains(.cleared(.cleared, automatic: true)))
    }

    func testTerminationClearsLedgerClipboardAndBrokerWithoutLockingGateOrSyncVault() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let harness = try makeHarness(now: { now })
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suite)
            harness.secretBoard.releaseGlobally()
            harness.brokerBoard.releaseGlobally()
        }

        harness.gate.authorize(reason: "copy secret") { _ in }
        harness.ledger.record(secret: "quit-secret")
        _ = harness.clipboard.copy("quit-secret", clearAfter: 90, pasteboard: harness.secretBoard, broker: nil) { _, _ in }
        try seedPendingBrokerRestore(broker: harness.broker, board: harness.brokerBoard)

        harness.coordinator.handle(.termination)

        XCTAssertEqual(
            harness.gate.lockState(),
            .unlocked(expiresAt: now.addingTimeInterval(BiometricGate.reuseWindow))
        )
        XCTAssertEqual(harness.vaultLocks.value, 0)
        XCTAssertEqual(harness.ledger.activeCount, 0)
        XCTAssertFalse(harness.clipboard.hasOutstandingSecret)
        XCTAssertNil(harness.secretBoard.string(forType: .string))
        XCTAssertEqual(harness.brokerBoard.string(forType: .string), "USER-OLD")
    }

    func testLockdownPreservesUserSupersededClipboardAcrossAllReasons() throws {
        for reason in SecretSessionLockdownCoordinator.LockdownReason.allCases {
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let harness = try makeHarness(now: { now })
            defer {
                harness.defaults.removePersistentDomain(forName: harness.suite)
                harness.secretBoard.releaseGlobally()
                harness.brokerBoard.releaseGlobally()
            }

            _ = harness.clipboard.copy("old-secret", clearAfter: 90, pasteboard: harness.secretBoard, broker: nil) { _, _ in }
            harness.secretBoard.clearContents()
            harness.secretBoard.setString("user-bank-account", forType: .string)

            try seedPendingBrokerRestore(broker: harness.broker, board: harness.brokerBoard)
            harness.brokerBoard.clearContents()
            harness.brokerBoard.setString("user-new-copy", forType: .string)

            if reason == .systemWake {
                now = now.addingTimeInterval(120)
            }
            harness.coordinator.handle(reason)

            XCTAssertEqual(
                harness.secretBoard.string(forType: .string),
                "user-bank-account",
                "\(reason) must never overwrite user-copied clipboard content"
            )
            XCTAssertEqual(
                harness.brokerBoard.string(forType: .string),
                "user-new-copy",
                "\(reason) must never overwrite user-copied broker pasteboard content"
            )
        }
    }

    func testHandleIsSafeFromBackgroundThread() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let harness = try makeHarness(now: { now })
        defer {
            harness.defaults.removePersistentDomain(forName: harness.suite)
            harness.secretBoard.releaseGlobally()
            harness.brokerBoard.releaseGlobally()
        }

        harness.gate.authorize(reason: "copy secret") { _ in }
        harness.ledger.record(secret: "bg-secret")
        _ = harness.clipboard.copy("bg-secret", clearAfter: 90, pasteboard: harness.secretBoard, broker: nil) { _, _ in }
        try seedPendingBrokerRestore(broker: harness.broker, board: harness.brokerBoard)

        let done = expectation(description: "background lockdown completed")
        DispatchQueue.global(qos: .userInitiated).async {
            harness.coordinator.handle(.systemSecurityBoundary)
            done.fulfill()
        }
        wait(for: [done], timeout: 2.0)

        XCTAssertEqual(harness.gate.lockState(), .locked)
        XCTAssertEqual(harness.vaultLocks.value, 1)
        XCTAssertEqual(harness.ledger.activeCount, 0)
        XCTAssertFalse(harness.clipboard.hasOutstandingSecret)
        XCTAssertNil(harness.secretBoard.string(forType: .string))
        XCTAssertEqual(harness.brokerBoard.string(forType: .string), "USER-OLD")
    }
}
