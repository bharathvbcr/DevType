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

    func testPromoteDeferredOnboardingToCompletedRequiresAXInputMonitoringAndLoadedIdentity() throws {
        let suite = "devtype.tests.onboarding.promote.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Not deferred yet: must not promote.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: true,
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
                canListenTap: true,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)

        // Input Monitoring still missing (AX-only grant): must stay deferred.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: false,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)

        // Identity not finished loading yet: must wait.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: true,
                cdHash: nil,
                path: "/Applications/DevType.app",
                cdHashLoadFinished: false,
                defaults: defaults
            )
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))

        // Accessibility + Input Monitoring granted + identity loaded: promotes to completedFull and clears deferred.
        XCTAssertTrue(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: true,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                designatedRequirement: "identifier \"com.devtype.app\"",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedFull)
        XCTAssertEqual(defaults.string(forKey: ProcessIdentity.onboardingCDHashDefaultsKey), "hash1")
        XCTAssertEqual(
            defaults.string(forKey: ProcessIdentity.onboardingDesignatedRequirementDefaultsKey),
            "identifier \"com.devtype.app\""
        )

        // Second call is a no-op once already promoted.
        XCTAssertFalse(
            ProcessIdentity.promoteDeferredOnboardingIfReady(
                canUseAX: true,
                canListenTap: true,
                cdHash: "hash1",
                path: "/Applications/DevType.app",
                cdHashLoadFinished: true,
                defaults: defaults
            )
        )
    }

    func testIsInstalledAtPreferredPathAcceptsSystemUserAndNestedApplicationsBundles() {
        let home = "/Users/tester"
        XCTAssertTrue(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Applications/DevType.app"))
        XCTAssertTrue(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Applications/DevType.app/"))
        XCTAssertTrue(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Applications/Utilities/DevType.app"))
        XCTAssertTrue(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Users/tester/Applications/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertTrue(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Users/tester/Applications/Tools/DevType.app",
                homeDirectory: home
            )
        )

        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Volumes/DevType/DevType.app"))
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Users/tester/Downloads/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/private/var/folders/xx/abc/T/AppTranslocation/12345678-1234-1234-1234-1234567890AB/d/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Users/tester/DevType/.build/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Applications/.build/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/tmp/DevType.app", homeDirectory: home))
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/tmp/build/DevType", homeDirectory: home))
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/ApplicationsFake/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Users/tester/ApplicationsFake/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Applications/../tmp/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Users/tester/Applications/../Downloads/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "/Applications/DevType", homeDirectory: home))
        XCTAssertFalse(ProcessIdentity.isInstalledAtPreferredPath(bundlePath: "", homeDirectory: home))
    }

    func testIsInstalledAtPreferredPathRejectsBundlesNestedInsideAnotherBundle() {
        let home = "/Users/tester"
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Applications/Foo.app/Contents/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Applications/Foo.app/DevType.app",
                homeDirectory: home
            )
        )
        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Users/tester/Applications/Tools/Bar.APP/Contents/Library/DevType.app",
                homeDirectory: home
            )
        )
        // A folder whose name merely contains "app" is still an ordinary subfolder.
        XCTAssertTrue(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: "/Applications/apps/DevType.app",
                homeDirectory: home
            )
        )
    }

    func testIsInstalledAtPreferredPathRejectsSymlinkPointingToTransientFolder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-preferred-path-symlink-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
        let userApps = fakeHome.appendingPathComponent("Applications", isDirectory: true)
        let transientTarget = root.appendingPathComponent("Downloads/DevType.app", isDirectory: true)
        try FileManager.default.createDirectory(at: userApps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: transientTarget, withIntermediateDirectories: true)

        let symlinkURL = userApps.appendingPathComponent("DevType.app")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: transientTarget)

        XCTAssertFalse(
            ProcessIdentity.isInstalledAtPreferredPath(
                bundlePath: symlinkURL.path,
                homeDirectory: fakeHome.path
            )
        )
    }

    func testDeferredOnboardingRemainsDeferredUntilExplicitCompletion() throws {
        let suite = "devtype.tests.onboarding.deferred.explicit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)

        // Granting Input Monitoring outside the wizard does not auto-promote `.deferred`.
        XCTAssertFalse(
            ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: true, defaults: defaults)
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .deferred)

        // Explicit completion via Finish on Step 3 transitions `.deferred` to completed.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash1",
            path: "/Applications/DevType.app",
            designatedRequirement: "identifier \"com.devtype.app\"",
            posture: .completedFull,
            defaults: defaults
        )
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertEqual(ProcessIdentity.onboardingPosture(defaults: defaults), .completedFull)
        XCTAssertEqual(defaults.string(forKey: ProcessIdentity.onboardingCDHashDefaultsKey), "hash1")
        XCTAssertEqual(
            defaults.string(forKey: ProcessIdentity.onboardingDesignatedRequirementDefaultsKey),
            "identifier \"com.devtype.app\""
        )
    }
}
