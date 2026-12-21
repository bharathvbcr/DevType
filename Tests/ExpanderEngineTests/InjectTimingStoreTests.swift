import XCTest
@testable import ExpanderEngine

/// §3.4 — every injection timing constant used to be a fixed guess. `InjectTimingStore` replaces
/// the two that matter with a measured per-bundle value. This covers the pure math; the
/// in-memory `init()` keeps the tests off the shared JSON file.
final class InjectTimingStoreTests: XCTestCase {

    // MARK: - percentile

    func testPercentileOfEmptyIsNil() {
        XCTAssertNil(InjectTimingStore.percentile(0.9, of: []))
    }

    func testPercentileOfSingleValue() {
        XCTAssertEqual(InjectTimingStore.percentile(0.9, of: [0.2]), 0.2)
        XCTAssertEqual(InjectTimingStore.percentile(0.0, of: [0.2]), 0.2)
        XCTAssertEqual(InjectTimingStore.percentile(1.0, of: [0.2]), 0.2)
    }

    func testPercentileIsNearestRankOverSortedInput() {
        let values: [Double] = [10, 1, 5, 3, 9, 7, 2, 8, 4, 6]  // 1…10 shuffled
        XCTAssertEqual(InjectTimingStore.percentile(0.0, of: values), 1)
        XCTAssertEqual(InjectTimingStore.percentile(1.0, of: values), 10)
        // rank = round(0.9 * 9) = 8 → sorted[8] == 9
        XCTAssertEqual(InjectTimingStore.percentile(0.9, of: values), 9)
        // rank = round(0.5 * 9) = 5 (Swift rounds .5 away from zero) → sorted[5] == 6
        XCTAssertEqual(InjectTimingStore.percentile(0.5, of: values), 6)
    }

    func testPercentileClampsFractionOutOfRange() {
        let values: [Double] = [1, 2, 3]
        XCTAssertEqual(InjectTimingStore.percentile(-4.0, of: values), 1)
        XCTAssertEqual(InjectTimingStore.percentile(9.0, of: values), 3)
    }

    func testPercentileIgnoresOriginalOrdering() {
        let ascending: [Double] = [0.01, 0.02, 0.30, 0.31]
        let descending: [Double] = Array(ascending.reversed())
        XCTAssertEqual(
            InjectTimingStore.percentile(0.9, of: ascending),
            InjectTimingStore.percentile(0.9, of: descending)
        )
    }

    // MARK: - blindRestoreDelay (the pre-§3.4 behaviour, kept for unknown apps)

    func testBlindRestoreDelayClampsToFloorForSmallPayloads() {
        XCTAssertEqual(InjectTimingStore.blindRestoreDelay(payloadBytes: 0), InjectTiming.restoreDelayFloor)
        XCTAssertEqual(InjectTimingStore.blindRestoreDelay(payloadBytes: 12), InjectTiming.restoreDelayFloor)
        // Negative bytes cannot happen, but must not produce a negative delay.
        XCTAssertEqual(InjectTimingStore.blindRestoreDelay(payloadBytes: -100), InjectTiming.restoreDelayFloor)
    }

    func testBlindRestoreDelayClampsToCeilingForHugePayloads() {
        XCTAssertEqual(
            InjectTimingStore.blindRestoreDelay(payloadBytes: 10_000_000),
            InjectTiming.restoreDelayCeiling
        )
    }

    func testBlindRestoreDelayScalesLinearlyInsideTheBand() {
        // 12_000 bytes / 40_000 B/s = 0.30 s — between the 0.15 floor and the 0.45 ceiling.
        let delay = InjectTimingStore.blindRestoreDelay(payloadBytes: 12_000)
        XCTAssertEqual(delay, 0.30, accuracy: 1e-9)
        XCTAssertGreaterThan(delay, InjectTiming.restoreDelayFloor)
        XCTAssertLessThan(delay, InjectTiming.restoreDelayCeiling)
    }

    func testBlindRestoreDelayIsMonotonic() {
        var previous = 0.0
        for bytes in stride(from: 0, through: 40_000, by: 2_000) {
            let delay = InjectTimingStore.blindRestoreDelay(payloadBytes: bytes)
            XCTAssertGreaterThanOrEqual(delay, previous)
            previous = delay
        }
    }

    // MARK: - Adaptation

    func testUnknownBundleGetsExactlyTheBlindDefaults() {
        let store = InjectTimingStore()
        XCTAssertNil(store.p90DeliveryLatency(bundleID: "com.example.never-seen"))
        XCTAssertEqual(
            store.restoreDelay(bundleID: "com.example.never-seen", payloadBytes: 4_000),
            InjectTimingStore.blindRestoreDelay(payloadBytes: 4_000)
        )
        XCTAssertEqual(
            store.holdTimeout(bundleID: "com.example.never-seen"),
            InjectTiming.pasteDeliveryHoldTimeout
        )
        // A nil / placeholder bundle ID must never learn or adapt.
        XCTAssertNil(store.p90DeliveryLatency(bundleID: nil))
        XCTAssertNil(store.p90DeliveryLatency(bundleID: ""))
    }

    func testTooFewSamplesStayOnTheBlindDefaults() {
        let store = InjectTimingStore()
        for _ in 0..<(InjectTimingStore.minSamplesForConfidence - 1) {
            store.recordDeliveryLatency(0.01, bundleID: "com.example.fast")
        }
        XCTAssertNil(store.p90DeliveryLatency(bundleID: "com.example.fast"))
        XCTAssertEqual(
            store.restoreDelay(bundleID: "com.example.fast", payloadBytes: 0),
            InjectTiming.restoreDelayFloor
        )
    }

    func testFastAppDropsBelowTheBlindFloorButNeverBelowTheAdaptiveFloor() {
        let store = InjectTimingStore()
        for _ in 0..<InjectTimingStore.minSamplesForConfidence {
            store.recordDeliveryLatency(0.001, bundleID: "com.example.fast")
        }
        let delay = store.restoreDelay(bundleID: "com.example.fast", payloadBytes: 0)
        XCTAssertLessThan(delay, InjectTiming.restoreDelayFloor)
        XCTAssertGreaterThanOrEqual(delay, InjectTiming.restoreDelayAdaptiveFloor)
    }

    func testSlowElectronHostGetsALongerHoldTimeout() {
        let store = InjectTimingStore()
        for _ in 0..<InjectTimingStore.minSamplesForConfidence {
            store.recordDeliveryLatency(0.30, bundleID: "com.example.slow")
        }
        let timeout = store.holdTimeout(bundleID: "com.example.slow")
        XCTAssertGreaterThan(timeout, InjectTiming.pasteDeliveryHoldTimeout)
        XCTAssertLessThanOrEqual(timeout, InjectTiming.pasteDeliveryHoldTimeoutCeiling)
    }

    func testImplausibleSamplesAreDiscarded() {
        let store = InjectTimingStore()
        for _ in 0..<(InjectTimingStore.minSamplesForConfidence + 2) {
            // Debugger stop / machine sleep artifacts.
            store.recordDeliveryLatency(InjectTimingStore.maxPlausibleLatency + 1, bundleID: "com.example.x")
            store.recordDeliveryLatency(-1, bundleID: "com.example.x")
        }
        XCTAssertNil(store.p90DeliveryLatency(bundleID: "com.example.x"))
    }

    func testSampleRingIsBounded() {
        let store = InjectTimingStore()
        for index in 0..<(InjectTimingStore.maxSamplesPerBundle * 3) {
            store.recordDeliveryLatency(Double(index % 5) / 100.0, bundleID: "com.example.ring")
        }
        // Still answers, and the summary reports at most the ring capacity.
        XCTAssertNotNil(store.p90DeliveryLatency(bundleID: "com.example.ring"))
        let line = store.summaryLines().first { $0.contains("com.example.ring") }
        XCTAssertNotNil(line)
        XCTAssertEqual(line?.contains("over \(InjectTimingStore.maxSamplesPerBundle) samples"), true)
    }

    // MARK: - §3.4 image bug

    func testImageRestoreDelayDoesNotSaturateInstantly() {
        // The text formula (bytes / 40_000) computed 25 s for a 1 MB image and clamped to the
        // 0.45 s ceiling — the number carried no information at all.
        let oneMegabyte = 1_000_000
        let delay = InjectTimingStore.imageRestoreDelay(payloadBytes: oneMegabyte)
        XCTAssertGreaterThanOrEqual(delay, InjectTiming.imageRestoreDelayFloor)
        XCTAssertLessThanOrEqual(delay, InjectTiming.imageRestoreDelayCeiling)
        XCTAssertNotEqual(
            delay,
            InjectTiming.imageRestoreDelayCeiling,
            "A 1 MB image must not saturate the image restore window."
        )
    }

    // MARK: - Post-paste settle profiles & schema v1 -> v2 migration

    func testPostPasteHostClassBuiltInDefaultsAndCanonicalization() {
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.google.Chrome"), .chromium)
        XCTAssertEqual(
            InjectTiming.postPasteHostClass(for: "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg"),
            .chromium
        )
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.tinyspeck.slackmacgap"), .electron)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.microsoft.VSCode"), .electron)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.todesktop.230313mzl4w4u92"), .electron)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.exafunction.windsurf"), .electron)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.vscodium"), .electron)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.jetbrains.intellij"), .jetbrains)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.jetbrains.pycharm"), .jetbrains)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.google.android.studio"), .jetbrains)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "dev.zed.Zed"), .zed)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "dev.zed.Zed-Preview"), .zed)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.apple.Safari"), .safari)
        XCTAssertEqual(
            InjectTiming.postPasteHostClass(for: "com.apple.Safari.WebApp.11111111-2222-3333-4444-555555555555"),
            .safari
        )
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "org.mozilla.firefox"), .firefox)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.microsoft.Word"), .office)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.apple.Terminal"), .generic)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: nil), .generic)

        let suiteName = "InjectTimingStoreTests.Defaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = InjectTimingStore(fileURL: nil, userDefaults: defaults)
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.google.Chrome"),
            InjectTiming.PostPasteHostClass.chromium.defaultSettleDelay,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.tinyspeck.slackmacgap"),
            InjectTiming.PostPasteHostClass.electron.defaultSettleDelay,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.jetbrains.intellij"),
            InjectTiming.PostPasteHostClass.jetbrains.defaultSettleDelay,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "dev.zed.Zed"),
            InjectTiming.PostPasteHostClass.zed.defaultSettleDelay,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.apple.Safari"),
            InjectTiming.PostPasteHostClass.safari.defaultSettleDelay,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "org.mozilla.firefox"),
            InjectTiming.PostPasteHostClass.firefox.defaultSettleDelay,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.microsoft.Word"),
            InjectTiming.PostPasteHostClass.office.defaultSettleDelay,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.apple.Terminal"),
            InjectTiming.postPasteSettleDefault,
            accuracy: 1e-9
        )
    }

    func testPostPasteSettleOverridesEnforceFloorCeilingAndPrecedence() {
        XCTAssertEqual(
            InjectTiming.clampedPostPasteSettle(0.001),
            InjectTiming.postPasteSettleFloor,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.clampedPostPasteSettle(9.0),
            InjectTiming.postPasteSettleCeiling,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.clampedPostPasteSettle(0),
            InjectTiming.postPasteSettleDefault,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.clampedPostPasteSettle(-0.5),
            InjectTiming.postPasteSettleDefault,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.clampedPostPasteSettle(.nan),
            InjectTiming.postPasteSettleDefault,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.clampedPostPasteSettle(.infinity),
            InjectTiming.postPasteSettleDefault,
            accuracy: 1e-9
        )

        let suiteName = "InjectTimingStoreTests.Overrides.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = InjectTimingStore(fileURL: nil, userDefaults: defaults)

        // Global UserDefaults override beats host-class default and clamps to ceiling.
        defaults.set(2.5, forKey: InjectTiming.postPasteSettleDefaultsKey)
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.google.Chrome"),
            InjectTiming.postPasteSettleCeiling,
            accuracy: 1e-9
        )

        // Persisted per-bundle profile beats global UserDefaults override.
        store.setPostPasteSettleProfile(0.22, forBundleID: "com.google.Chrome")
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.google.Chrome"),
            0.22,
            accuracy: 1e-9
        )

        // Per-bundle UserDefaults override beats persisted profile and clamps to floor.
        defaults.set(
            ["com.google.Chrome": 0.005],
            forKey: InjectTiming.postPasteSettleOverridesDefaultsKey
        )
        XCTAssertEqual(
            store.postPasteSettleDelay(bundleID: "com.google.Chrome"),
            InjectTiming.postPasteSettleFloor,
            accuracy: 1e-9
        )
    }

    func testSchemaV1MigratesCleanlyToV2PreservingDeliveryLatenciesAndSettleProfiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("InjectTimingMigration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent(InjectTimingStore.persistenceFileName)
        let v1JSON = """
        {
          "version": 1,
          "samples": {
            "com.apple.TextEdit": [0.04, 0.05, 0.06, 0.07]
          }
        }
        """
        try Data(v1JSON.utf8).write(to: fileURL)

        let suiteName = "InjectTimingStoreTests.Migration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Loading v1 preserves recorded latency samples without losing them.
        let migrated = InjectTimingStore(fileURL: fileURL, userDefaults: defaults)
        XCTAssertEqual(
            try XCTUnwrap(migrated.p90DeliveryLatency(bundleID: "com.apple.TextEdit")),
            0.07,
            accuracy: 1e-9
        )
        XCTAssertNil(migrated.persistedPostPasteSettleProfile(forBundleID: "com.apple.TextEdit"))

        // Persisting settle profiles writes schema v2 with floor/ceiling clamping.
        migrated.setPostPasteSettleProfile(0.001, forBundleID: "com.google.Chrome")
        migrated.setPostPasteSettleProfile(5.0, forBundleID: "com.microsoft.Word")
        migrated.setPostPasteSettleProfile(0.25, forBundleID: "com.tinyspeck.slackmacgap")
        migrated.saveNowForTesting()

        let persistedData = try Data(contentsOf: fileURL)
        let persistedJSON = try XCTUnwrap(String(data: persistedData, encoding: .utf8))
        XCTAssertTrue(persistedJSON.contains("\"version\":2"), persistedJSON)

        // Reloading from disk restores both v1 latency samples and clamped v2 settle profiles.
        let reloaded = InjectTimingStore(fileURL: fileURL, userDefaults: defaults)
        XCTAssertEqual(
            try XCTUnwrap(reloaded.p90DeliveryLatency(bundleID: "com.apple.TextEdit")),
            0.07,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            reloaded.postPasteSettleDelay(bundleID: "com.google.Chrome"),
            InjectTiming.postPasteSettleFloor,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            reloaded.postPasteSettleDelay(bundleID: "com.microsoft.Word"),
            InjectTiming.postPasteSettleCeiling,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            reloaded.postPasteSettleDelay(bundleID: "com.tinyspeck.slackmacgap"),
            0.25,
            accuracy: 1e-9
        )
    }

    func testPacingDelayClampingAndCompletionTimeoutScaling() {
        XCTAssertEqual(InjectTiming.clampedKeystrokeDelayMs(-10), 0)
        XCTAssertEqual(InjectTiming.clampedKeystrokeDelayMs(0), 0)
        XCTAssertEqual(InjectTiming.clampedKeystrokeDelayMs(25), 25)
        XCTAssertEqual(InjectTiming.clampedKeystrokeDelayMs(120), 50)
        XCTAssertNil(InjectTiming.clampedOptionalKeystrokeDelayMs(nil))
        XCTAssertEqual(InjectTiming.clampedOptionalKeystrokeDelayMs(75), 50)

        XCTAssertEqual(InjectTiming.clampedBackspaceDelayMs(-3), 0)
        XCTAssertEqual(InjectTiming.clampedBackspaceDelayMs(12), 12)
        XCTAssertEqual(InjectTiming.clampedBackspaceDelayMs(80), 50)
        XCTAssertNil(InjectTiming.clampedOptionalBackspaceDelayMs(nil))
        XCTAssertEqual(InjectTiming.clampedOptionalBackspaceDelayMs(-1), 0)

        // Zero or invalid paced duration preserves the baseline 10s watchdog timeout.
        XCTAssertEqual(
            InjectTiming.injectCompletionTimeout(expectedPacedDuration: 0),
            InjectTiming.injectCompletionTimeout,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.injectCompletionTimeout(expectedPacedDuration: -5),
            InjectTiming.injectCompletionTimeout,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.injectCompletionTimeout(expectedPacedDuration: .nan),
            InjectTiming.injectCompletionTimeout,
            accuracy: 1e-9
        )
        // Valid paced expansions extend the timeout and clamp at maxPacedCompletionTimeout.
        XCTAssertEqual(
            InjectTiming.injectCompletionTimeout(expectedPacedDuration: 12.0),
            InjectTiming.injectCompletionTimeout + 12.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            InjectTiming.injectCompletionTimeout(expectedPacedDuration: 500.0),
            InjectTiming.maxPacedCompletionTimeout,
            accuracy: 1e-9
        )
    }

    /// App rules match bundle IDs regardless of case, so their settle delays must too, including
    /// delays already saved under a mixed-case key.
    func testPostPasteSettleProfilesMatchBundleIDsRegardlessOfCase() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-timing-case-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("inject-timing.json")
        try Data(#"{"version":2,"samples":{},"settleProfiles":{"com.Example.Saved":0.3}}"#.utf8)
            .write(to: fileURL)

        let store = InjectTimingStore(fileURL: fileURL)
        XCTAssertEqual(store.persistedPostPasteSettleProfile(forBundleID: "com.Example.Saved"), 0.3)
        XCTAssertEqual(store.persistedPostPasteSettleProfile(forBundleID: "com.example.saved"), 0.3)

        store.setPostPasteSettleProfile(0.2, forBundleID: "com.example.TYPED")
        XCTAssertEqual(store.postPasteSettleDelay(bundleID: "com.Example.typed"), 0.2)

        store.setPostPasteSettleProfile(nil, forBundleID: "COM.EXAMPLE.SAVED")
        XCTAssertNil(store.persistedPostPasteSettleProfile(forBundleID: "com.Example.Saved"))
    }
}
