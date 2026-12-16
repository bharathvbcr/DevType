import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Release benchmark for `PostPasteActionCoordinator` dispatch. Lives in the release-clean
/// `DevTypeBenchmarkTests` target so `DEVTYPE_BENCH_ONLY=1` (Scripts/run-benchmarks.sh)
/// compiles it. The metric keeps its `PostPasteActionCoordinatorTests` suite label, the
/// label the baselines and the full-tier required suites name. Set `DEVTYPE_BENCH=1` to run.
final class PostPasteActionCoordinatorBenchmarkTests: XCTestCase {
    private final class ScheduledWorkQueue {
        struct Item {
            let delay: TimeInterval
            let work: () -> Void
        }

        private(set) var items: [Item] = []

        func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) {
            items.append(Item(delay: delay, work: work))
        }

        func runNext() {
            guard !items.isEmpty else { return }
            let next = items.removeFirst()
            next.work()
        }
    }

    private func makeReading(
        _ verification: DeliveryVerifier.TextDeliveryVerification,
        reason: DeliveryVerifier.UnavailableReason? = nil
    ) -> DeliveryVerifier.FocusedDeliveryReading {
        DeliveryVerifier.FocusedDeliveryReading(
            verification: verification,
            unavailableReason: reason,
            replacementElement: nil
        )
    }

    private func makeTempPolicyStore() throws -> (dir: URL, store: AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeCoordinatorBenchPolicy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("injection-policies.json")))
    }


    func testCoordinatorDispatch1000Benchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let (dir, policyStore) = try makeTempPolicyStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        policyStore.setGlobalPolicy(AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys))

        let suiteName = "PostPasteCoordinatorBench.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let timing = InjectTimingStore(fileURL: nil, userDefaults: defaults)
        let queue = ScheduledWorkQueue()
        let coordinator = PostPasteActionCoordinator(
            timing: timing,
            policyStore: policyStore,
            schedule: queue.schedule,
            legacyActionsAfterUnverifiedPasteOverride: { nil }
        )

        let deliveredReport = PasteboardBroker.PasteDeliveryReport(result: .delivered)
        let unreadableReport = PasteboardBroker.PasteDeliveryReport(
            result: .unavailable,
            unverifiedReason: .axUnreadable
        )
        let readableMissReport = PasteboardBroker.PasteDeliveryReport(
            result: .unavailable,
            unverifiedReason: .axReadableMiss
        )

        let deliveredRequest = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.TextEdit",
            cursorOffset: 5,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )
        let unreadableRequest = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.tinyspeck.slackmacgap",
            cursorOffset: 4,
            totalUTF16Length: 12,
            trailingKeys: ["tab", "enter"]
        )
        let readableMissRequest = PostPasteActionCoordinator.ActionRequest(
            bundleID: "com.apple.Notes",
            cursorOffset: 3,
            totalUTF16Length: 10,
            trailingKeys: ["enter"]
        )

        BenchmarkGate.assertWithin(
            "PostPasteActionCoordinator dispatch x1000",
            metricID: "post_paste.coordinator_dispatch_1000",
            suite: "PostPasteActionCoordinatorTests",
            ceilingMs: 50,
            warmup: 1,
            runs: 5
        ) {
            var completed = 0
            let deliveredHooks = PostPasteActionCoordinator.Hooks(
                canContinue: { true },
                operationIsCurrent: { true },
                readDeferredDelivery: { self.makeReading(.unavailable, reason: .fieldUnreadable) },
                positionCursor: { _, done in done() },
                postTrailingKeys: { _, _ in },
                recordDeferredConfirmation: { _ in },
                logDeferredUnconfirmed: { _ in },
                finish: { _ in completed += 1 }
            )
            let lateConfirmHooks = PostPasteActionCoordinator.Hooks(
                canContinue: { true },
                operationIsCurrent: { true },
                readDeferredDelivery: { self.makeReading(.delivered) },
                positionCursor: { _, done in done() },
                postTrailingKeys: { _, _ in },
                recordDeferredConfirmation: { _ in },
                logDeferredUnconfirmed: { _ in },
                finish: { _ in completed += 1 }
            )

            for index in 0..<1_000 {
                switch index % 3 {
                case 0:
                    coordinator.handlePostedPaste(
                        report: deliveredReport,
                        request: deliveredRequest,
                        hooks: deliveredHooks
                    )
                case 1:
                    coordinator.handlePostedPaste(
                        report: unreadableReport,
                        request: unreadableRequest,
                        hooks: deliveredHooks
                    )
                default:
                    coordinator.handlePostedPaste(
                        report: readableMissReport,
                        request: readableMissRequest,
                        hooks: lateConfirmHooks
                    )
                }
                while !queue.items.isEmpty {
                    queue.runNext()
                }
            }
            XCTAssertEqual(completed, 1_000)
            XCTAssertTrue(queue.items.isEmpty)
        }
    }
}
