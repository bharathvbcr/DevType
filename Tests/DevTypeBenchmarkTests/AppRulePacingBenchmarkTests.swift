import BenchmarkTestSupport
import CoreGraphics
import Foundation
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// Headless release benchmarks for `AppRuleStore` lookups (rule hits and unconfigured-bundle
/// linear-scan misses under `NSLock`), `TextInjectionPipeline` pacing policy resolution, and
/// `HIDKeyPoster.postUnicodeInsertAsync` / `sendBackspacesAsync` on both zero-delay and paced
/// burst paths with injectable `CommandEventIO` (zero wall-clock sleeps).
final class AppRulePacingBenchmarkTests: XCTestCase {
    private enum Ceiling {
        // 30,000 lookups, half of them misses that compare all 50 rules case-insensitively:
        // 171 ms (about 6 us each) on the hosted xcode-27 image, 2026-12-22.
        static let ruleStoreHitMiss10kMs: Double = 350
        static let pipelinePolicyResolve5kMs: Double = 60
        // Unchanged code reads 56 to 128 ms (median 77 ms) on the hosted xcode-27 image, 2026-12-28.
        static let hidUnicodeZeroVsPaced200Ms: Double = 180
        static let hidBackspaceZeroVsPaced200Ms: Double = 90
    }

    private static let benchmarkSuite = "AppRulePacingBenchmarkTests"

    private func makePopulatedRuleStore(ruleCount: Int = 50) -> (store: AppRuleStore, configuredBundles: [String]) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-app-rule-bench-\(UUID().uuidString).json")
        let store = AppRuleStore(
            fileURL: tempURL,
            selfBundleIdentifierProvider: { "com.devtype.bench.self" }
        )
        store.persistOverride = { _, _ in }

        var configuredBundles: [String] = []
        configuredBundles.reserveCapacity(ruleCount)
        for index in 0..<ruleCount {
            let bundleID = "com.example.configured.app\(index)"
            configuredBundles.append(bundleID)
            let isMuted = index % 5 == 0
            let hasPacing = index % 3 == 0
            let rule = AppRule(
                enabled: !isMuted,
                expansionPolicy: index % 2 == 0 ? .default : nil,
                injectionPolicy: hasPacing
                    ? AppInjectionPolicy(
                        backend: .auto,
                        keystrokeDelayMs: 8,
                        backspaceDelayMs: 6
                    )
                    : nil
            )
            store.setRule(rule, for: bundleID)
        }
        return (store, configuredBundles)
    }

    func testAppRuleStoreHitAndMissLookups10k() throws {
        try BenchmarkGate.requireBenchMode()
        let (store, configuredBundles) = makePopulatedRuleStore(ruleCount: 50)
        let unconfiguredBundles = (0..<50).map { "com.unconfigured.external.app\($0)" }

        var blockedCount = 0
        var policyOverrideCount = 0
        var pacedCount = 0

        BenchmarkGate.assertWithin(
            "AppRuleStore hit+miss lookups under NSLock x10k",
            metricID: "app_rule_pacing.rule_store_hit_miss_10k",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.ruleStoreHitMiss10kMs
        ) {
            var localBlocked = 0
            var localPolicyOverrides = 0
            var localPaced = 0

            for index in 0..<5_000 {
                let hitBundle = configuredBundles[index % configuredBundles.count]
                if store.isBlocked(hitBundle) {
                    localBlocked += 1
                }
                if store.expansionPolicy(for: hitBundle) != nil {
                    localPolicyOverrides += 1
                }
                let resolvedHit = store.resolvedInjectionPolicy(for: hitBundle)
                if resolvedHit.keystrokeDelayMs > 0 {
                    localPaced += 1
                }

                let missBundle = unconfiguredBundles[index % unconfiguredBundles.count]
                if store.isBlocked(missBundle) {
                    localBlocked += 1
                }
                if store.expansionPolicy(for: missBundle) != nil {
                    localPolicyOverrides += 1
                }
                let resolvedMiss = store.resolvedInjectionPolicy(for: missBundle)
                if resolvedMiss.keystrokeDelayMs > 0 {
                    localPaced += 1
                }
            }

            blockedCount = localBlocked
            policyOverrideCount = localPolicyOverrides
            pacedCount = localPaced
        }

        XCTAssertEqual(blockedCount, 1_000)
        XCTAssertEqual(policyOverrideCount, 2_500)
        XCTAssertEqual(pacedCount, 1_700)
    }

    func testPipelinePacingPolicyResolution5k() throws {
        try BenchmarkGate.requireBenchMode()
        let (store, configuredBundles) = makePopulatedRuleStore(ruleCount: 40)
        let policyStore = AppInjectionPolicyStore(ruleStore: store)
        let bundles: [String] = [
            configuredBundles[0],
            configuredBundles[3],
            configuredBundles[6],
            "com.microsoft.rdc.macos",
            "com.apple.ScreenSharing",
            "com.apple.TextEdit",
            "com.unconfigured.pacing.target"
        ]

        var timeoutSum = 0.0
        BenchmarkGate.assertWithin(
            "TextInjectionPipeline pacing policy resolve x5k",
            metricID: "app_rule_pacing.pipeline_policy_resolve_5k",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.pipelinePolicyResolve5kMs
        ) {
            var localSum = 0.0
            for index in 0..<5_000 {
                let bundleID = bundles[index % bundles.count]
                let policy = policyStore.resolvedPolicy(for: bundleID)
                let expectedPacedDuration =
                    Double(8 * policy.backspaceDelayMs) / 1_000.0
                        + Double(64 * policy.keystrokeDelayMs) / 1_000.0
                localSum += InjectTiming.injectCompletionTimeout(
                    expectedPacedDuration: expectedPacedDuration
                )
            }
            timeoutSum = localSum
        }

        XCTAssertGreaterThan(timeoutSum, 0)
    }

    func testHIDKeyPosterUnicodeInsertZeroDelayVsPaced200() throws {
        try BenchmarkGate.requireBenchMode()
        var postedEvents = 0
        var scheduledCount = 0
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { true },
                post: { _ in postedEvents += 1 },
                pause: {},
                scheduleAfter: { _, work in
                    scheduledCount += 1
                    work()
                }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )
        let events = try XCTUnwrap(
            HIDKeyPoster.unicodeInsertEvents(for: "DevType paced unicode insert 01!")
        )
        XCTAssertEqual(events.count, 32)

        var totalPostedZeroDelay = 0
        var totalPostedPaced = 0
        BenchmarkGate.assertWithin(
            "HIDKeyPoster.postUnicodeInsertAsync zero+paced x200",
            metricID: "app_rule_pacing.hid_unicode_zero_vs_paced_200",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.hidUnicodeZeroVsPaced200Ms
        ) {
            postedEvents = 0
            scheduledCount = 0
            var zeroDelayCount = 0
            var pacedCount = 0
            for _ in 0..<200 {
                hid.postUnicodeInsertAsync(events, keystrokeDelayMs: 0) { posted in
                    zeroDelayCount += posted
                }
                hid.postUnicodeInsertAsync(events, keystrokeDelayMs: 12) { posted in
                    pacedCount += posted
                }
            }
            totalPostedZeroDelay = zeroDelayCount
            totalPostedPaced = pacedCount
        }

        XCTAssertEqual(totalPostedZeroDelay, 6_400)
        XCTAssertEqual(totalPostedPaced, 6_400)
        XCTAssertEqual(postedEvents, 25_600)
        XCTAssertEqual(scheduledCount, 200 * (events.count - 1))
    }

    func testHIDKeyPosterSendBackspacesZeroDelayVsPaced200() throws {
        try BenchmarkGate.requireBenchMode()
        var postedEvents = 0
        var scheduledCount = 0
        let hid = HIDKeyPoster(
            commandEventIO: .init(
                canPost: { true },
                post: { _ in postedEvents += 1 },
                pause: {},
                scheduleAfter: { _, work in
                    scheduledCount += 1
                    work()
                }
            ),
            layout: KeyboardLayoutState(provider: InjectionHarness.NoLayout())
        )

        var completedZeroDelay = 0
        var completedPaced = 0
        BenchmarkGate.assertWithin(
            "HIDKeyPoster.sendBackspacesAsync zero+paced x200",
            metricID: "app_rule_pacing.hid_backspace_zero_vs_paced_200",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.hidBackspaceZeroVsPaced200Ms
        ) {
            postedEvents = 0
            scheduledCount = 0
            var localZero = 0
            var localPaced = 0
            for _ in 0..<200 {
                hid.sendBackspacesAsync(
                    count: 16,
                    backspaceDelayMs: 0,
                    shouldContinue: { true },
                    completion: { ok in
                        if ok { localZero += 1 }
                    }
                )
                hid.sendBackspacesAsync(
                    count: 16,
                    backspaceDelayMs: 12,
                    shouldContinue: { true },
                    completion: { ok in
                        if ok { localPaced += 1 }
                    }
                )
            }
            completedZeroDelay = localZero
            completedPaced = localPaced
        }

        XCTAssertEqual(completedZeroDelay, 200)
        XCTAssertEqual(completedPaced, 200)
        XCTAssertEqual(postedEvents, 200 * 16 * 4)
        // Zero-delay schedules 1 settle callback; paced schedules 15 inter-key delays + 1 trailing settle.
        XCTAssertEqual(scheduledCount, 200 * (1 + 16))
    }
}
