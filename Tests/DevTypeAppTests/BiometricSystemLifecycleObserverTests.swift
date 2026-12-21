import AppKit
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

private final class LockedIntCounter: @unchecked Sendable {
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

final class BiometricSystemLifecycleObserverTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let testBundleIDKey = "testBundleIdentifier"

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "devtype.tests.biometric-lifecycle.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        return (store, suite)
    }

    private func postAppActivation(
        on center: NotificationCenter,
        bundleIdentifier: String?
    ) {
        var userInfo: [AnyHashable: Any] = [:]
        if let bundleIdentifier {
            userInfo[Self.testBundleIDKey] = bundleIdentifier
        }
        center.post(
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            userInfo: userInfo.isEmpty ? nil : userInfo
        )
    }

    func testLifecycleNotificationsInvalidateGateAndForceFreshPrompt() {
        let (store, suite) = makeDefaults()
        defer { store.removePersistentDomain(forName: suite) }

        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized]
        )
        let gate = BiometricGate(authenticator: stub, clock: { self.now }, defaults: store)

        let observer = BiometricSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            ownBundleIdentifier: { "com.bharathvbcr.DevType" },
            isAuthorizationInFlight: { gate.isAuthorizationInFlight },
            initialFrontmostBundleIdentifier: { "com.apple.Safari" },
            activatedBundleIdentifier: { $0.userInfo?[Self.testBundleIDKey] as? String },
            onInvalidate: { gate.invalidate() }
        )
        defer { observer.invalidate() }

        let triggers: [(String, () -> Void)] = [
            ("willSleep", {
                workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
            }),
            ("screensDidSleep", {
                workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
            }),
            ("sessionDidResignActive", {
                workspaceCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
            }),
            ("screenIsLocked", {
                distributedCenter.post(
                    name: BiometricSystemLifecycleObserver.screenIsLockedNotification,
                    object: nil
                )
            }),
            ("appSwitch", {
                self.postAppActivation(on: workspaceCenter, bundleIdentifier: "com.apple.Terminal")
            })
        ]

        for (index, (label, trigger)) in triggers.enumerated() {
            var outcome: BiometricGate.Outcome?
            gate.authorize(reason: "reveal \(label)") { outcome = $0 }
            XCTAssertEqual(outcome, .authorized, label)
            XCTAssertEqual(stub.evaluateCount, index + 1, label)
            XCTAssertEqual(gate.lastSuccessForTesting, now, label)
            XCTAssertEqual(
                gate.lockState(),
                .unlocked(expiresAt: now.addingTimeInterval(BiometricGate.reuseWindow)),
                label
            )

            let generationBefore = gate.authorizationGenerationForTesting
            trigger()

            XCTAssertNil(gate.lastSuccessForTesting, "\(label) must clear lastSuccess")
            XCTAssertEqual(
                gate.authorizationGenerationForTesting,
                generationBefore + 1,
                "\(label) must increment authorizationGeneration"
            )
            XCTAssertEqual(gate.lockState(), .locked, "\(label) must lock BiometricGate")
        }

        var finalOutcome: BiometricGate.Outcome?
        gate.authorize(reason: "reveal after app switch") { finalOutcome = $0 }
        XCTAssertEqual(finalOutcome, .authorized)
        XCTAssertEqual(
            stub.evaluateCount,
            triggers.count + 1,
            "Next authorize after invalidation must force a fresh prompt."
        )
    }

    func testTransientTouchIDAndDevTypeActivationDuringInFlightPromptPreservesReuseWindow() {
        let (store, suite) = makeDefaults()
        defer { store.removePersistentDomain(forName: suite) }

        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        var replies: [(Bool, Error?) -> Void] = []
        let authenticator = LocalAuthenticationAuthenticator(
            availabilityProbe: { .biometry("Touch ID") },
            evaluator: { _, _, _, completion in replies.append(completion) }
        )
        let gate = BiometricGate(authenticator: authenticator, clock: { self.now }, defaults: store)

        let observer = BiometricSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            ownBundleIdentifier: { "com.bharathvbcr.DevType" },
            isAuthorizationInFlight: { gate.isAuthorizationInFlight },
            initialFrontmostBundleIdentifier: { "com.apple.Safari" },
            activatedBundleIdentifier: { $0.userInfo?[Self.testBundleIDKey] as? String },
            onInvalidate: { gate.invalidate() }
        )
        defer { observer.invalidate() }

        var firstOutcome: BiometricGate.Outcome?
        gate.authorize(reason: "reveal first secret") { firstOutcome = $0 }
        XCTAssertTrue(gate.isAuthorizationInFlight)
        XCTAssertEqual(replies.count, 1)

        // Transient macOS Touch ID / authentication agents and DevType itself must not invalidate
        // an in-flight authorization prompt.
        for bundleID in [
            "com.apple.SecurityAgent",
            "com.apple.CoreAuthentication.UI",
            "com.apple.LocalAuthentication.UIAgent",
            "com.apple.LocalAuthenticationUI",
            "com.bharathvbcr.DevType"
        ] {
            postAppActivation(on: workspaceCenter, bundleIdentifier: bundleID)
        }

        XCTAssertEqual(
            gate.authorizationGenerationForTesting,
            0,
            "Transient auth-agent or DevType activation during an in-flight prompt must not invalidate the gate."
        )

        replies[0](true, nil)
        XCTAssertFalse(gate.isAuthorizationInFlight)
        XCTAssertEqual(firstOutcome, .authorized)
        XCTAssertEqual(gate.lastSuccessForTesting, now)

        // Dismissing Touch ID reactivates the same host app (Safari): reuse window stays intact.
        postAppActivation(on: workspaceCenter, bundleIdentifier: "com.apple.Safari")
        XCTAssertEqual(gate.lastSuccessForTesting, now)
        XCTAssertEqual(gate.authorizationGenerationForTesting, 0)

        var secondOutcome: BiometricGate.Outcome?
        gate.authorize(reason: "reveal second secret") { secondOutcome = $0 }
        XCTAssertEqual(secondOutcome, .authorized)
        XCTAssertEqual(
            replies.count,
            1,
            "Copying a second secret in the same active app must reuse the 30-second window."
        )

        // Switching to a different target application invalidates immediately.
        postAppActivation(on: workspaceCenter, bundleIdentifier: "com.apple.Terminal")
        XCTAssertNil(gate.lastSuccessForTesting)
        XCTAssertEqual(gate.authorizationGenerationForTesting, 1)
        XCTAssertEqual(gate.lockState(), .locked)

        var thirdOutcome: BiometricGate.Outcome?
        gate.authorize(reason: "reveal after app switch") { thirdOutcome = $0 }
        XCTAssertEqual(replies.count, 2, "Switching apps must force a fresh Touch ID prompt.")
        replies[1](true, nil)
        XCTAssertEqual(thirdOutcome, .authorized)
    }

    func testMissingBundleIdentifierOnAppActivationFailsClosed() {
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let invalidations = LockedIntCounter()

        let observer = BiometricSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            ownBundleIdentifier: { "com.bharathvbcr.DevType" },
            isAuthorizationInFlight: { false },
            initialFrontmostBundleIdentifier: { "com.apple.Safari" },
            activatedBundleIdentifier: { $0.userInfo?[Self.testBundleIDKey] as? String },
            onInvalidate: { invalidations.increment() }
        )
        defer { observer.invalidate() }

        postAppActivation(on: workspaceCenter, bundleIdentifier: nil)
        XCTAssertEqual(invalidations.value, 1)
    }

    func testObserverInvalidateAndDeinitStopNotificationDelivery() {
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let invalidations = LockedIntCounter()

        let observer = BiometricSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            ownBundleIdentifier: { "com.bharathvbcr.DevType" },
            isAuthorizationInFlight: { false },
            initialFrontmostBundleIdentifier: { "com.apple.Safari" },
            activatedBundleIdentifier: { $0.userInfo?[Self.testBundleIDKey] as? String },
            onInvalidate: { invalidations.increment() }
        )

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(invalidations.value, 1)

        observer.invalidate()
        observer.invalidate()

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        distributedCenter.post(
            name: BiometricSystemLifecycleObserver.screenIsLockedNotification,
            object: nil
        )
        postAppActivation(on: workspaceCenter, bundleIdentifier: "com.apple.Terminal")
        XCTAssertEqual(
            invalidations.value,
            1,
            "Invalidating the observer must stop all further lifecycle notifications."
        )

        var ephemeralObserver: BiometricSystemLifecycleObserver? = BiometricSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter,
            ownBundleIdentifier: { "com.bharathvbcr.DevType" },
            isAuthorizationInFlight: { false },
            initialFrontmostBundleIdentifier: { "com.apple.Safari" },
            activatedBundleIdentifier: { $0.userInfo?[Self.testBundleIDKey] as? String },
            onInvalidate: { invalidations.increment() }
        )

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(invalidations.value, 2)

        ephemeralObserver = nil
        _ = ephemeralObserver

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        distributedCenter.post(
            name: BiometricSystemLifecycleObserver.screenIsLockedNotification,
            object: nil
        )
        postAppActivation(on: workspaceCenter, bundleIdentifier: "com.apple.Notes")
        XCTAssertEqual(
            invalidations.value,
            2,
            "Deallocating the observer must remove all notification tokens."
        )
    }

    func testAppDelegateWiresBiometricLifecycleObserverAndTerminationTeardown() throws {
        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")

        let launchBody = try SourceTree.functionBody("func applicationDidFinishLaunching(", in: delegate)
        XCTAssertTrue(launchBody.contains("BiometricSystemLifecycleObserver"))
        XCTAssertTrue(launchBody.contains("BiometricGate.shared.invalidate()"))

        let resignBody = try SourceTree.functionBody("func applicationDidResignActive(", in: delegate)
        XCTAssertTrue(resignBody.contains("BiometricGate.shared.invalidate()"))

        let terminateBody = try SourceTree.functionBody("func applicationWillTerminate(", in: delegate)
        XCTAssertTrue(terminateBody.contains("biometricLifecycleObserver?.invalidate()"))
    }
}
