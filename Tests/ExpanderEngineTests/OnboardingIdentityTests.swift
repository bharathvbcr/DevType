import XCTest
@testable import ExpanderEngine

final class OnboardingIdentityTests: XCTestCase {

    func testCanFinishOnboardingGates() {
        // Finish advances on Accessibility only; Listen/tap and background CDHash load are non-blocking.
        XCTAssertTrue(
            ProcessIdentity.canFinishOnboarding(
                canListenTap: true,
                tapRunning: false,
                canUseAX: true,
                cdHash: "abc",
                cdHashLoadFinished: true
            ),
            "Listen/tap incomplete must not block Finish when AX is granted"
        )
        XCTAssertTrue(
            ProcessIdentity.canFinishOnboarding(
                canListenTap: false,
                tapRunning: false,
                canUseAX: true,
                cdHash: "abc",
                cdHashLoadFinished: true
            ),
            "Finish with AX only (Listen denied)"
        )
        XCTAssertFalse(
            ProcessIdentity.canFinishOnboarding(
                canListenTap: true,
                tapRunning: true,
                canUseAX: false,
                cdHash: "abc",
                cdHashLoadFinished: true
            ),
            "AX required for Finish"
        )
        XCTAssertTrue(
            ProcessIdentity.canFinishOnboarding(
                canListenTap: true,
                tapRunning: true,
                canUseAX: true,
                cdHash: nil,
                cdHashLoadFinished: false
            ),
            "Finish must not block while CDHash loads in the background"
        )
        XCTAssertTrue(
            ProcessIdentity.canFinishOnboarding(
                canListenTap: true,
                tapRunning: true,
                canUseAX: true,
                cdHash: "abc",
                cdHashLoadFinished: true
            )
        )
        XCTAssertTrue(
            ProcessIdentity.canAdvanceFromVerify(
                canListenTap: true,
                tapRunning: true,
                canUseAX: true
            )
        )
        XCTAssertTrue(
            ProcessIdentity.canAdvanceFromVerify(
                canListenTap: false,
                tapRunning: false,
                canUseAX: true
            ),
            "Verify advances with AX even when Listen/tap incomplete"
        )
        XCTAssertFalse(
            ProcessIdentity.canAdvanceFromVerify(
                canListenTap: true,
                tapRunning: true,
                canUseAX: false
            )
        )
    }

    func testIdentityChangeDetectionNilToHash() {
        let suite = "devtype.tests.identity.nilhash.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        ProcessIdentity.markOnboardingCompleted(
            cdHash: "stored-hash",
            path: "/Applications/DevType.app",
            defaults: defaults
        )

        XCTAssertFalse(
            ProcessIdentity.shouldReOnboardForIdentityChange(
                defaults: defaults,
                currentCDHash: nil,
                currentPath: "/Applications/DevType.app"
            ),
            "Nil current CDHash (still loading) must not look like a stable match or mismatch"
        )
        // Legacy rows without a stored designated requirement still treat CDHash churn as identity change.
        XCTAssertTrue(
            ProcessIdentity.shouldReOnboardForIdentityChange(
                defaults: defaults,
                currentCDHash: "different-hash",
                currentPath: "/Applications/DevType.app"
            ),
            "After nil→hash resolves to a different value with no stored requirement, re-onboard"
        )
        XCTAssertFalse(
            ProcessIdentity.shouldReOnboardForIdentityChange(
                defaults: defaults,
                currentCDHash: "stored-hash",
                currentPath: "/Applications/DevType.app"
            )
        )
        // Once a requirement is recorded, CDHash churn alone must not re-onboard.
        defaults.set(
            "identifier \"com.devtype.app\" and certificate root = H\"abc\"",
            forKey: ProcessIdentity.onboardingDesignatedRequirementDefaultsKey
        )
        XCTAssertFalse(
            ProcessIdentity.shouldReOnboardForIdentityChange(
                defaults: defaults,
                currentCDHash: "different-hash",
                currentPath: "/Applications/DevType.app",
                currentDesignatedRequirement: "identifier \"com.devtype.app\" and certificate root = H\"abc\""
            )
        )
    }

    func testRequestNeverAutoOpensSettings() {
        XCTAssertFalse(
            PermissionRequester.autoOpensSettingsAfterRequest,
            "Request must never auto-open Settings; Open is an explicit separate action"
        )
    }

    func testDualInstallWarningWhenBothExist() {
        let warning = ProcessIdentity.dualInstallWarning(
            runningPath: "/Users/me/Code/DevType/.build/DevType.app",
            applicationsExists: true,
            buildBundleExists: true
        )
        XCTAssertNotNil(warning)
        XCTAssertTrue(warning!.contains(ProcessIdentity.preferredInstalledAppPath))
        // Running Applications while a .build package is also present must still warn.
        let appsRunning = ProcessIdentity.dualInstallWarning(
            runningPath: "/Applications/DevType.app",
            applicationsExists: true,
            buildBundleExists: true
        )
        XCTAssertNotNil(appsRunning)
        XCTAssertTrue(appsRunning!.contains(".build"))
        XCTAssertNil(
            ProcessIdentity.dualInstallWarning(
                runningPath: "/Applications/DevType.app",
                applicationsExists: true,
                buildBundleExists: false
            )
        )
    }

    func testBackfillOnboardingCDHashIfNeeded() {
        let suite = "devtype.tests.backfill.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: ProcessIdentity.onboardingCompletedDefaultsKey)
        defaults.set("/Applications/DevType.app", forKey: ProcessIdentity.onboardingPathDefaultsKey)
        XCTAssertTrue(
            ProcessIdentity.backfillOnboardingCDHashIfNeeded(currentCDHash: "newhash", defaults: defaults)
        )
        XCTAssertEqual(defaults.string(forKey: ProcessIdentity.onboardingCDHashDefaultsKey), "newhash")
        XCTAssertFalse(
            ProcessIdentity.backfillOnboardingCDHashIfNeeded(currentCDHash: "other", defaults: defaults)
        )
    }

    func testRememberAccessibilityGrantedBoundToCDHash() {
        let suite = "devtype.tests.tcc.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(defaults.string(forKey: ProcessIdentity.accessibilityGrantedCDHashDefaultsKey))
        ProcessIdentity.rememberAccessibilityGranted(false, cdHash: "abc", defaults: defaults)
        XCTAssertNil(defaults.string(forKey: ProcessIdentity.accessibilityGrantedCDHashDefaultsKey))
        ProcessIdentity.rememberAccessibilityGranted(true, cdHash: "abc", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: ProcessIdentity.accessibilityGrantedCDHashDefaultsKey), "abc")
    }

    func testOnboardingCompletedPersistence() {
        let suite = "devtype.tests.onboarding.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash1",
            path: "/Users/me/.build/DevType.app",
            defaults: defaults
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertEqual(defaults.string(forKey: ProcessIdentity.onboardingCDHashDefaultsKey), "hash1")
        XCTAssertEqual(
            defaults.string(forKey: ProcessIdentity.onboardingPathDefaultsKey),
            ProcessIdentity.normalizedBundlePath("/Users/me/.build/DevType.app")
        )
    }

    func testUpdateOnboardingIdentityStopsRecoveryLoop() {
        let suite = "devtype.tests.onboarding.update.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "old-hash",
            path: "/Applications/DevType.app",
            defaults: defaults
        )
        XCTAssertTrue(
            ProcessIdentity.shouldReOnboardForIdentityChange(
                defaults: defaults,
                currentCDHash: "new-hash",
                currentPath: "/Applications/DevType.app"
            )
        )
        ProcessIdentity.updateOnboardingIdentity(
            cdHash: "new-hash",
            path: "/Applications/DevType.app",
            defaults: defaults
        )
        XCTAssertFalse(
            ProcessIdentity.shouldReOnboardForIdentityChange(
                defaults: defaults,
                currentCDHash: "new-hash",
                currentPath: "/Applications/DevType.app"
            )
        )
        XCTAssertEqual(defaults.string(forKey: ProcessIdentity.onboardingCDHashDefaultsKey), "new-hash")
    }

    func testNeedsCursorHIDHelper() {
        XCTAssertFalse(InjectionPlanner.needsCursorHID(cursorOffset: nil, totalLength: 10))
        XCTAssertFalse(InjectionPlanner.needsCursorHID(cursorOffset: 10, totalLength: 10))
        XCTAssertTrue(InjectionPlanner.needsCursorHID(cursorOffset: 3, totalLength: 10))
        XCTAssertTrue(InjectionPlanner.needsCursorHID(cursorOffset: 3, totalUTF16Length: 10))
    }

    func testCanFinishOnboardingWithoutPostEvents() {
        // Post is optional — Finish needs AX (+ CDHash load finished); Listen/tap not required.
        XCTAssertTrue(
            ProcessIdentity.canFinishOnboarding(
                canListenTap: true,
                tapRunning: true,
                canUseAX: true,
                cdHash: "abc",
                cdHashLoadFinished: true
            )
        )
        XCTAssertTrue(
            ProcessIdentity.canFinishOnboarding(
                canListenTap: false,
                tapRunning: false,
                canUseAX: true,
                cdHash: nil,
                cdHashLoadFinished: true
            ),
            "AX-only Finish without Listen/tap/Post"
        )
    }

    func testOnboardingDeferredPersistenceAndCompletionClearsDeferred() throws {
        let suite = "devtype.tests.onboarding.deferred.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))

        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))

        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-deferred-clear",
            path: "/Applications/DevType.app",
            defaults: defaults
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
    }

    func testPromoteDeferredOnboardingToCompletedRequiresAXAndLoadedIdentity() throws {
        let suite = "devtype.tests.onboarding.promote.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Not deferred yet: must not promote.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))

        ProcessIdentity.markOnboardingDeferred(defaults: defaults)

        // Accessibility still missing: must stay deferred.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: false,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))

        // Identity not finished loading yet: must wait.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                cdHash: nil,
                path: "/Applications/DevType.app",
                cdHashLoadFinished: false,
                defaults: defaults
            )
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))

        // Accessibility granted + identity loaded: promotes to completed and clears deferred.
        XCTAssertTrue(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                designatedRequirement: "identifier \"com.devtype.app\"",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertEqual(defaults.string(forKey: ProcessIdentity.onboardingCDHashDefaultsKey), "hash1")
        XCTAssertEqual(
            defaults.string(forKey: ProcessIdentity.onboardingDesignatedRequirementDefaultsKey),
            "identifier \"com.devtype.app\""
        )

        // Second call is a no-op once already promoted.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
    }

    func testIsInstalledAtPreferredPathOnlyAcceptsCanonicalApplicationsBundle() {
        XCTAssertTrue(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Applications/DevType.app"))
        XCTAssertTrue(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Applications/DevType.app/"))

        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Volumes/DevType/DevType.app"))
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Users/tester/Downloads/DevType.app"))
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Users/tester/DevType/.build/DevType.app"))
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/tmp/build/DevType"))
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: ""))
    }

    func testOnboardingPermissionPosturePersistenceAndLegacyDefault() throws {
        let suite = "devtype.tests.onboarding.posture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Fresh install has no posture yet.
        XCTAssertNil(ProcessIdentity.onboardingPermissionPosture(defaults: defaults))

        // Deferring onboarding persists deferredLimitedMode.
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
            .deferredLimitedMode
        )

        // Finishing with Accessibility only persists accessibilityOnly and clears deferred.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-ax-only",
            path: "/Applications/DevType.app",
            inputMonitoringGranted: false,
            defaults: defaults
        )
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
            .accessibilityOnly
        )
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))

        // Finishing with both permissions persists full posture.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-full",
            path: "/Applications/DevType.app",
            inputMonitoringGranted: true,
            defaults: defaults
        )
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
            .full
        )

        // Legacy install: onboardingCompleted == true with no stored posture key defaults to .full.
        let legacySuite = "devtype.tests.onboarding.posture.legacy.\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }

        legacyDefaults.set(true, forKey: ProcessIdentity.onboardingCompletedDefaultsKey)
        XCTAssertNil(legacyDefaults.string(forKey: ProcessIdentity.onboardingPermissionPostureDefaultsKey))
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: legacyDefaults),
            .full
        )
    }

    func testPromoteDeferredAndUpgradeAccessibilityOnlyPosture() throws {
        let suite = "devtype.tests.onboarding.posture.upgrade.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Deferred -> Accessibility granted without Input Monitoring promotes to .accessibilityOnly.
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        XCTAssertTrue(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: false,
                cdHash: "hash-promote-ax",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
            .accessibilityOnly
        )

        // Still no Input Monitoring -> upgrade is a no-op.
        XCTAssertFalse(
            ProcessIdentity.upgradeOnboardingPostureIfNeeded(
                canListenTap: false,
                defaults: defaults
            )
        )
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
            .accessibilityOnly
        )

        // Input Monitoring later granted -> upgrades posture to .full.
        XCTAssertTrue(
            ProcessIdentity.upgradeOnboardingPostureIfNeeded(
                canListenTap: true,
                defaults: defaults
            )
        )
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
            .full
        )

        // Subsequent call is a no-op once already .full.
        XCTAssertFalse(
            ProcessIdentity.upgradeOnboardingPostureIfNeeded(
                canListenTap: true,
                defaults: defaults
            )
        )

        // Deferred -> both AX and Input Monitoring granted promotes directly to .full.
        let fullSuite = "devtype.tests.onboarding.posture.promoteFull.\(UUID().uuidString)"
        let fullDefaults = try XCTUnwrap(UserDefaults(suiteName: fullSuite))
        defer { fullDefaults.removePersistentDomain(forName: fullSuite) }

        ProcessIdentity.markOnboardingDeferred(defaults: fullDefaults)
        XCTAssertTrue(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: true,
                cdHash: "hash-promote-full",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: fullDefaults
            )
        )
        XCTAssertEqual(
            ProcessIdentity.onboardingPermissionPosture(defaults: fullDefaults),
            .full
        )
    }

    func testSnapshotMissingRequiredPermissionsRespectsPostureWithoutWeakeningBlocksDefaultEventTap() {
        let noneGranted = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let bothGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)

        // blocksDefaultEventTap still requires both Input Monitoring and Accessibility.
        XCTAssertTrue(noneGranted.blocksDefaultEventTap)
        XCTAssertTrue(axOnly.blocksDefaultEventTap)
        XCTAssertTrue(listenOnly.blocksDefaultEventTap)
        XCTAssertFalse(bothGranted.blocksDefaultEventTap)

        // Deferred Limited Mode and nil never trigger automatic recovery.
        for snapshot in [noneGranted, axOnly, listenOnly, bothGranted] {
            XCTAssertFalse(
                ProcessIdentity.snapshotMissingRequiredPermissions(snapshot, for: .deferredLimitedMode)
            )
            XCTAssertFalse(
                ProcessIdentity.snapshotMissingRequiredPermissions(snapshot, for: nil)
            )
        }

        // Accessibility-only posture requires AX, not Input Monitoring.
        XCTAssertTrue(ProcessIdentity.snapshotMissingRequiredPermissions(noneGranted, for: .accessibilityOnly))
        XCTAssertFalse(ProcessIdentity.snapshotMissingRequiredPermissions(axOnly, for: .accessibilityOnly))
        XCTAssertTrue(ProcessIdentity.snapshotMissingRequiredPermissions(listenOnly, for: .accessibilityOnly))
        XCTAssertFalse(ProcessIdentity.snapshotMissingRequiredPermissions(bothGranted, for: .accessibilityOnly))

        // Full posture requires both Input Monitoring and Accessibility.
        XCTAssertTrue(ProcessIdentity.snapshotMissingRequiredPermissions(noneGranted, for: .full))
        XCTAssertTrue(ProcessIdentity.snapshotMissingRequiredPermissions(axOnly, for: .full))
        XCTAssertTrue(ProcessIdentity.snapshotMissingRequiredPermissions(listenOnly, for: .full))
        XCTAssertFalse(ProcessIdentity.snapshotMissingRequiredPermissions(bothGranted, for: .full))
    }
}
