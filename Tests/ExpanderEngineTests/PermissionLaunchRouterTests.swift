import Foundation
import XCTest
@testable import ExpanderEngine

final class PermissionLaunchRouterTests: XCTestCase {
    private static let allSnapshots: [PermissionSnapshot] = {
        var result: [PermissionSnapshot] = []
        for canListenTap in [false, true] {
            for canUseAX in [false, true] {
                for canPostEvents in [false, true] {
                    result.append(
                        PermissionSnapshot(
                            canListenTap: canListenTap,
                            canUseAX: canUseAX,
                            canPostEvents: canPostEvents
                        )
                    )
                }
            }
        }
        return result
    }()

    // MARK: - Exhaustive routing matrix

    func testExhaustiveLaunchRoutingMatrix() {
        let postures: [OnboardingPosture] = [
            .notStarted,
            .deferred,
            .completedAccessibilityOnly,
            .completedFull
        ]

        for posture in postures {
            for snapshot in Self.allSnapshots {
                for identityChanged in [false, true] {
                    for versionChanged in [false, true] {
                        for dismissed in [false, true] {
                            let decision = PermissionLaunchRouter.decide(
                                snapshot: snapshot,
                                posture: posture,
                                identityChanged: identityChanged,
                                versionChanged: versionChanged,
                                onboardingDismissedThisLaunch: dismissed
                            )

                            let expected: PermissionLaunchDecision
                            switch posture {
                            case .notStarted:
                                expected = dismissed ? .none : .openOnboarding
                            case .deferred:
                                expected = .none
                            case .completedAccessibilityOnly:
                                if !snapshot.canUseAX {
                                    expected = .openRecovery
                                } else if identityChanged {
                                    expected = .reconcileIdentity
                                } else {
                                    expected = .none
                                }
                            case .completedFull:
                                if snapshot.blocksDefaultEventTap {
                                    expected = .openRecovery
                                } else if identityChanged {
                                    expected = .reconcileIdentity
                                } else {
                                    expected = .none
                                }
                            }

                            XCTAssertEqual(
                                decision,
                                expected,
                                "Mismatch for posture=\(posture) snapshot=\(snapshot) identityChanged=\(identityChanged) versionChanged=\(versionChanged) dismissed=\(dismissed)"
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Scenario tests

    func testNotStartedOpensOnboardingUnlessDismissedThisLaunch() {
        let missingAll = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: missingAll,
                posture: .notStarted,
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .openOnboarding
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: missingAll,
                posture: .notStarted,
                identityChanged: false,
                versionChanged: true,
                onboardingDismissedThisLaunch: true
            ),
            .none
        )
    }

    func testDeferredNeverOpensRecoveryPopupOnSubsequentLaunch() {
        let missingAll = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: missingAll,
                posture: .deferred,
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .none
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: missingAll,
                posture: .deferred,
                identityChanged: true,
                versionChanged: true,
                onboardingDismissedThisLaunch: false
            ),
            .none
        )
    }

    func testCompletedAccessibilityOnlySkipsRecoveryWhenOnlyInputMonitoringIsMissing() {
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: axOnly,
                posture: .completedAccessibilityOnly,
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .none
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: axOnly,
                posture: .completedAccessibilityOnly,
                identityChanged: false,
                versionChanged: true,
                onboardingDismissedThisLaunch: false
            ),
            .none
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: axOnly,
                posture: .completedAccessibilityOnly,
                identityChanged: true,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .reconcileIdentity
        )
    }

    func testCompletedAccessibilityOnlyOpensRecoveryWhenAccessibilityIsLost() {
        let missingAX = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let listenWithoutAX = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true)

        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: missingAX,
                posture: .completedAccessibilityOnly,
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .openRecovery
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: listenWithoutAX,
                posture: .completedAccessibilityOnly,
                identityChanged: true,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .openRecovery
        )
    }

    func testCompletedFullOpensRecoveryWhenListenOrAccessibilityIsMissingAndReconcilesWhenValid() {
        let full = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        let missingListen = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)

        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: full,
                posture: .completedFull,
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .none
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: full,
                posture: .completedFull,
                identityChanged: true,
                versionChanged: true,
                onboardingDismissedThisLaunch: false
            ),
            .reconcileIdentity
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: missingListen,
                posture: .completedFull,
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .openRecovery
        )
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: missingListen,
                posture: .completedFull,
                identityChanged: true,
                versionChanged: true,
                onboardingDismissedThisLaunch: false
            ),
            .openRecovery
        )
    }

    // MARK: - ProcessIdentity posture persistence

    func testProcessIdentityPosturePersistenceAndLegacyFallback() throws {
        let suite = "devtype.tests.onboarding.posture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .notStarted)

        // Legacy deferred default without posture key resolves to .deferred.
        defaults.set(true, forKey: ProcessIdentity.onboardingDeferredDefaultsKey)
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)

        // Legacy completed default without posture key resolves to .completedFull.
        defaults.set(true, forKey: ProcessIdentity.onboardingCompletedDefaultsKey)
        defaults.set(false, forKey: ProcessIdentity.onboardingDeferredDefaultsKey)
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedFull)

        // Explicit Accessibility-only completion persists .completedAccessibilityOnly.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-ax-only",
            path: "/Applications/DevType.app",
            posture: .completedAccessibilityOnly,
            defaults: defaults
        )
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedAccessibilityOnly)
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))

        // Explicit full completion persists .completedFull.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-full",
            path: "/Applications/DevType.app",
            posture: .completedFull,
            defaults: defaults
        )
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedFull)
    }

    func testPromoteDeferredOnboardingRequiresBothAXAndInputMonitoring() throws {
        let axSuite = "devtype.tests.onboarding.promote.axOnly.\(UUID().uuidString)"
        let axDefaults = try XCTUnwrap(UserDefaults(suiteName: axSuite))
        defer { axDefaults.removePersistentDomain(forName: axSuite) }

        ProcessIdentity.markOnboardingDeferred(defaults: axDefaults)
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: axDefaults), .deferred)

        // External Accessibility-only grant leaves onboarding deferred so Home banner and menu stay visible.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: false,
                cdHash: "hash-ax",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: axDefaults
            )
        )
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: axDefaults), .deferred)
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: axDefaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: axDefaults))

        let fullSuite = "devtype.tests.onboarding.promote.full.\(UUID().uuidString)"
        let fullDefaults = try XCTUnwrap(UserDefaults(suiteName: fullSuite))
        defer { fullDefaults.removePersistentDomain(forName: fullSuite) }

        ProcessIdentity.markOnboardingDeferred(defaults: fullDefaults)
        XCTAssertTrue(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: true,
                cdHash: "hash-full",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: fullDefaults
            )
        )
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: fullDefaults), .completedFull)
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: fullDefaults))
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: fullDefaults))
    }

    func testAccessibilityOnlyPostureUpgradesToFullOnceInputMonitoringIsGranted() throws {
        let suite = "devtype.tests.onboarding.upgrade.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Nothing to upgrade before onboarding completes, or while deferred.
        XCTAssertFalse(ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: true, defaults: defaults))
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        XCTAssertFalse(ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: true, defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)

        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-ax-only",
            path: "/Applications/DevType.app",
            posture: .completedAccessibilityOnly,
            defaults: defaults
        )
        // Input Monitoring still missing: the accepted Accessibility-only posture stays.
        XCTAssertFalse(ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: false, defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedAccessibilityOnly)

        XCTAssertTrue(ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: true, defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedFull)
        XCTAssertFalse(ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: true, defaults: defaults))

        // A later Input Monitoring revocation now routes to Recovery again.
        let revoked = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: revoked,
                posture: ProcessIdentity.onboardingPosture(defaults: defaults),
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .openRecovery
        )
    }

    func testDeferredPostureStaysDeferredUntilExplicitCompletion() throws {
        let suite = "devtype.tests.onboarding.deferred.router.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)

        // External grants do not auto-promote `.deferred`, and launch routing stays `.none`.
        XCTAssertFalse(ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: true, defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)
        let fullSnapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        XCTAssertEqual(
            PermissionLaunchRouter.decide(
                snapshot: fullSnapshot,
                posture: ProcessIdentity.onboardingPosture(defaults: defaults),
                identityChanged: false,
                versionChanged: false,
                onboardingDismissedThisLaunch: false
            ),
            .none
        )

        // Only explicit completion transitions `.deferred` to a completed posture.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-full",
            path: "/Applications/DevType.app",
            posture: .completedFull,
            defaults: defaults
        )
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedFull)
    }

    // MARK: - What Setup remembers between launches

    func testSetupMemoryIsReadOnceOrUntilCleared() throws {
        let suite = "com.devtype.tests.setupMemory.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(ProcessIdentity.consumeReopenSetupOnLaunch(defaults: defaults))
        ProcessIdentity.markReopenSetupOnLaunch(defaults: defaults)
        XCTAssertTrue(ProcessIdentity.consumeReopenSetupOnLaunch(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.consumeReopenSetupOnLaunch(defaults: defaults), "Setup returns once")

        ProcessIdentity.markRelaunchedToApply([.accessibility, .inputMonitoring], defaults: defaults)
        XCTAssertEqual(
            ProcessIdentity.consumeRelaunchedToApply(defaults: defaults),
            [.accessibility, .inputMonitoring]
        )
        XCTAssertEqual(ProcessIdentity.consumeRelaunchedToApply(defaults: defaults), [])
        ProcessIdentity.markRelaunchedToApply([.postEvent], defaults: defaults)
        ProcessIdentity.markRelaunchedToApply([], defaults: defaults)
        XCTAssertEqual(ProcessIdentity.consumeRelaunchedToApply(defaults: defaults), [])

        XCTAssertFalse(ProcessIdentity.continuedWithoutInputMonitoring(defaults: defaults))
        ProcessIdentity.setContinuedWithoutInputMonitoring(true, defaults: defaults)
        XCTAssertTrue(ProcessIdentity.continuedWithoutInputMonitoring(defaults: defaults))
        ProcessIdentity.setContinuedWithoutInputMonitoring(false, defaults: defaults)
        XCTAssertFalse(ProcessIdentity.continuedWithoutInputMonitoring(defaults: defaults))
    }
}
