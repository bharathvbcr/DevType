import AppKit
import XCTest
@testable import ExpanderEngine

final class LastExternalAppTrackerTests: XCTestCase {

    // MARK: - LastExternalAppTracker

    func testColdLaunchHasNoTrackedExternalApp() {
        let center = NotificationCenter()
        let tracker = LastExternalAppTracker(
            notificationCenter: center,
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )
        tracker.start()
        defer { tracker.stop() }

        XCTAssertNil(tracker.lastExternalApp)
    }

    func testRecordsExternalAppAndUpdatesOnSubsequentSwitch() {
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )
        var observerCount = 0
        let token = tracker.addObserver { observerCount += 1 }
        defer { tracker.removeObserver(token) }

        XCTAssertTrue(
            tracker.recordActivation(
                bundleIdentifier: "com.microsoft.VSCode",
                localizedName: "Visual Studio Code",
                processIdentifier: 1_001
            )
        )
        XCTAssertEqual(
            tracker.lastExternalApp,
            ExternalAppDescriptor(
                bundleIdentifier: "com.microsoft.VSCode",
                localizedName: "Visual Studio Code"
            )
        )
        XCTAssertEqual(observerCount, 1)

        XCTAssertTrue(
            tracker.recordActivation(
                bundleIdentifier: "com.apple.Safari",
                localizedName: "Safari",
                processIdentifier: 1_002
            )
        )
        XCTAssertEqual(
            tracker.lastExternalApp,
            ExternalAppDescriptor(
                bundleIdentifier: "com.apple.Safari",
                localizedName: "Safari"
            )
        )
        XCTAssertEqual(observerCount, 2)
    }

    func testIgnoresOwnProcessOwnBundleEmptyBundleAndBackgroundOnlyApps() {
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )

        XCTAssertTrue(
            tracker.recordActivation(
                bundleIdentifier: "com.microsoft.VSCode",
                localizedName: "Visual Studio Code",
                processIdentifier: 1_001
            )
        )

        // Own PID
        XCTAssertFalse(
            tracker.recordActivation(
                bundleIdentifier: "com.other.App",
                localizedName: "Other",
                processIdentifier: 4_242
            )
        )
        // Own bundle ID (case-insensitive)
        XCTAssertFalse(
            tracker.recordActivation(
                bundleIdentifier: "COM.DEVTYPE.DEVTYPE",
                localizedName: "DevType",
                processIdentifier: 9_999
            )
        )
        // Missing / empty bundle ID
        XCTAssertFalse(
            tracker.recordActivation(
                bundleIdentifier: nil,
                localizedName: "Agent",
                processIdentifier: 1_003
            )
        )
        XCTAssertFalse(
            tracker.recordActivation(
                bundleIdentifier: "   ",
                localizedName: "Blank",
                processIdentifier: 1_004
            )
        )
        // Background-only (.prohibited) process
        XCTAssertFalse(
            tracker.recordActivation(
                bundleIdentifier: "com.apple.background.daemon",
                localizedName: "Daemon",
                processIdentifier: 1_005,
                activationPolicy: .prohibited
            )
        )

        // Previously tracked external app remains intact.
        XCTAssertEqual(
            tracker.lastExternalApp,
            ExternalAppDescriptor(
                bundleIdentifier: "com.microsoft.VSCode",
                localizedName: "Visual Studio Code"
            )
        )
    }

    func testFallsBackToBundleIdentifierWhenLocalizedNameMissing() {
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )

        XCTAssertTrue(
            tracker.recordActivation(
                bundleIdentifier: "com.example.Tool",
                localizedName: "   ",
                processIdentifier: 2_001
            )
        )
        XCTAssertEqual(
            tracker.lastExternalApp,
            ExternalAppDescriptor(
                bundleIdentifier: "com.example.Tool",
                localizedName: "com.example.Tool"
            )
        )
    }

    func testConcurrentReadsAndWritesAreThreadSafe() {
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )

        DispatchQueue.concurrentPerform(iterations: 200) { index in
            if index % 2 == 0 {
                _ = tracker.recordActivation(
                    bundleIdentifier: "com.example.App\(index)",
                    localizedName: "App \(index)",
                    processIdentifier: pid_t(1_000 + index)
                )
            } else {
                _ = tracker.lastExternalApp
            }
        }

        XCTAssertNotNil(tracker.lastExternalApp)
    }

    // MARK: - AppMuteStore self-exclusion

    func testAppMuteStoreRejectsSelfInMuteMuteFrontmostAndIsMuted() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeSelfMute-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("muted-apps.json")

        // Seed a legacy file that already contains DevType's bundle ID to prove `isMuted`
        // still refuses to mute DevType (protecting Home scratchpad expansion).
        let legacyData = try JSONEncoder().encode(["com.devtype.DevType", "com.apple.Safari"])
        try legacyData.write(to: fileURL, options: .atomic)

        let store = AppMuteStore(fileURL: fileURL)
        store.selfBundleIdentifierProvider = { "com.devtype.DevType" }

        XCTAssertFalse(store.isMuted("com.devtype.DevType"))
        XCTAssertFalse(store.isMuted("COM.DEVTYPE.DEVTYPE"))
        XCTAssertTrue(store.isMuted("com.apple.Safari"))

        // Fresh store: mute(_:) and muteFrontmost() must refuse DevType case-insensitively.
        let cleanURL = directory.appendingPathComponent("muted-clean.json")
        let cleanStore = AppMuteStore(fileURL: cleanURL)
        cleanStore.selfBundleIdentifierProvider = { "com.devtype.DevType" }
        cleanStore.frontmostBundleIdentifierProvider = { "COM.DEVTYPE.DEVTYPE" }

        cleanStore.mute("com.devtype.DevType")
        cleanStore.mute("  COM.DEVTYPE.DEVTYPE \n")
        XCTAssertTrue(cleanStore.allMuted().isEmpty)
        XCTAssertNil(cleanStore.muteFrontmost())
        XCTAssertTrue(cleanStore.allMuted().isEmpty)

        // External frontmost app succeeds.
        cleanStore.frontmostBundleIdentifierProvider = { "com.microsoft.VSCode" }
        XCTAssertEqual(cleanStore.muteFrontmost(), "com.microsoft.VSCode")
        XCTAssertTrue(cleanStore.isMuted("com.microsoft.VSCode"))
    }

    // MARK: - AIPreferences self-exclusion

    func testAIPreferencesRejectsSelfBundleIDAndPreservesEmptyAllowlist() {
        let originalList = AIPreferences.typedPathAllowlist
        let originalProvider = AIPreferences.selfBundleIdentifierProvider
        defer {
            AIPreferences.typedPathAllowlist = originalList
            AIPreferences.selfBundleIdentifierProvider = originalProvider
        }

        AIPreferences.selfBundleIdentifierProvider = { "com.devtype.DevType" }
        AIPreferences.typedPathAllowlist = []

        AIPreferences.addTypedPathApp("com.devtype.DevType")
        AIPreferences.addTypedPathApp("  COM.DEVTYPE.DEVTYPE  ")

        XCTAssertTrue(AIPreferences.typedPathAllowlist.isEmpty)
        XCTAssertTrue(AIPreferences.isTypedPathAllowed(bundleID: "com.microsoft.VSCode"))

        AIPreferences.addTypedPathApp("com.microsoft.VSCode")
        XCTAssertEqual(AIPreferences.typedPathAllowlist, ["com.microsoft.VSCode"])
    }
}
