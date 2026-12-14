import Foundation
import XCTest
@testable import ExpanderEngine

final class ResourceGovernorTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        SnippetSearch.invalidateIndexCache()
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - SnippetSearch Eviction

    func testSnippetSearchEvictsIndexAndQueryCachesOnWarningAndCriticalPressure() {
        SnippetSearch.invalidateIndexCache()
        let governor = ResourceGovernor()
        let token = SnippetSearch.registerWithResourceGovernor(governor)
        defer { governor.unregister(token) }

        let snippets = (0..<50).map { index in
            SnippetModel(
                title: "Private Title \(index)",
                triggerKeyword: ";sec\(index)",
                replacementText: "Top secret replacement body \(index)"
            )
        }
        let groups = [SnippetGroup(name: "SecretGroup", snippets: snippets)]

        _ = SnippetSearch.run(query: "sec1", in: groups, includeDisabled: true)
        _ = SnippetSearch.run(query: "sec2", in: groups, includeDisabled: false)
        XCTAssertGreaterThan(SnippetSearch.cachedQueryCountForTesting, 0)
        XCTAssertGreaterThan(SnippetSearch.resourceCacheMetrics().itemCount, 0)

        let warningOutcomes = governor.simulateMemoryPressure(.warning)
        XCTAssertEqual(warningOutcomes.count, 1)
        XCTAssertEqual(warningOutcomes[0].participantName, "SnippetSearch")
        XCTAssertGreaterThan(warningOutcomes[0].evictedItems, 0)
        XCTAssertEqual(SnippetSearch.cachedQueryCountForTesting, 0)
        XCTAssertEqual(SnippetSearch.resourceCacheMetrics().itemCount, 0)

        // Repopulate and verify critical pressure also clears cleanly.
        _ = SnippetSearch.run(query: "sec3", in: groups, includeDisabled: true)
        XCTAssertGreaterThan(SnippetSearch.cachedQueryCountForTesting, 0)

        let criticalOutcomes = governor.simulateMemoryPressure(.critical)
        XCTAssertEqual(criticalOutcomes.count, 1)
        XCTAssertGreaterThan(criticalOutcomes[0].evictedItems, 0)
        XCTAssertEqual(SnippetSearch.cachedQueryCountForTesting, 0)
    }

    // MARK: - DevLogMirror Trimming

    func testDevLogMirrorTrimsOnWarningAndClearsOnCriticalWithExactAccounting() {
        let governor = ResourceGovernor()
        let mirror = DevLogMirror(capacity: 200, byteCapacity: 64 * 1_024) { _ in [] }
        let token = mirror.registerWithResourceGovernor(governor)
        defer { governor.unregister(token) }

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let lines = (0..<120).map { index in
            DevLogMirror.Line(
                date: baseDate.addingTimeInterval(Double(index)),
                category: "App",
                level: "info",
                message: "synthetic event #\(index)"
            )
        }
        mirror.mergeLocked(lines)
        XCTAssertEqual(mirror.count, 120)
        XCTAssertEqual(mirror.health.unaccountedEntryCount, 0)

        let warningOutcomes = governor.simulateMemoryPressure(.warning)
        XCTAssertEqual(warningOutcomes.count, 1)
        XCTAssertEqual(warningOutcomes[0].participantName, "DevLogMirror")
        XCTAssertGreaterThan(warningOutcomes[0].evictedItems, 0)
        XCTAssertLessThanOrEqual(mirror.count, 50)
        XCTAssertEqual(
            mirror.health.unaccountedEntryCount,
            0,
            "Memory-pressure trimming must update eviction accounting so no entries look unaccounted"
        )

        let criticalOutcomes = governor.simulateMemoryPressure(.critical)
        XCTAssertEqual(criticalOutcomes.count, 1)
        XCTAssertGreaterThan(criticalOutcomes[0].evictedItems, 0)
        XCTAssertEqual(mirror.count, 0)
        XCTAssertEqual(mirror.health.unaccountedEntryCount, 0)
    }

    // MARK: - WhisperServerController Governance

    func testIdleManagedWhisperServerIsStoppedOnWarningPressure() async throws {
        let fixture = try makeWhisperLaunchFixture(port: 18_191)
        let probeCounter = ProbeCounter()
        let controller = WhisperServerController(
            binaryPathProvider: { fixture.scriptURL.path },
            modelDirectory: fixture.directory,
            artifactProvider: { _ in fixture.artifact },
            readinessProbe: { _, _ in
                // First probe checks port-busy (must return false); subsequent probes report ready.
                probeCounter.next() > 1
            },
            isDictationActiveProvider: { false }
        )
        defer { controller.stopIfManaged() }

        let startResult = await controller.start(model: "fixture", endpoint: fixture.endpoint)
        guard case .success = startResult else {
            return XCTFail("Expected managed server to start, got \(startResult)")
        }
        XCTAssertTrue(controller.isManagedByApp)

        let governor = ResourceGovernor()
        let token = controller.registerWithResourceGovernor(governor)
        defer { governor.unregister(token) }

        let outcomes = governor.simulateMemoryPressure(.warning)
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0].participantName, "WhisperServerController")
        XCTAssertEqual(outcomes[0].evictedItems, 1)
        XCTAssertNil(outcomes[0].skippedReason)
        XCTAssertFalse(controller.isManagedByApp)
    }

    func testActiveDictationProtectsManagedWhisperServerFromMemoryPressure() async throws {
        let fixture = try makeWhisperLaunchFixture(port: 18_192)
        let probeCounter = ProbeCounter()
        let activeFlag = LockedBool(true)
        let controller = WhisperServerController(
            binaryPathProvider: { fixture.scriptURL.path },
            modelDirectory: fixture.directory,
            artifactProvider: { _ in fixture.artifact },
            readinessProbe: { _, _ in
                probeCounter.next() > 1
            },
            isDictationActiveProvider: { activeFlag.value }
        )
        defer { controller.stopIfManaged() }

        let startResult = await controller.start(model: "fixture", endpoint: fixture.endpoint)
        guard case .success = startResult else {
            return XCTFail("Expected managed server to start, got \(startResult)")
        }
        XCTAssertTrue(controller.isManagedByApp)

        let governor = ResourceGovernor()
        let token = controller.registerWithResourceGovernor(governor)
        defer { governor.unregister(token) }

        let criticalOutcomes = governor.simulateMemoryPressure(.critical)
        XCTAssertEqual(criticalOutcomes.count, 1)
        XCTAssertEqual(criticalOutcomes[0].evictedItems, 0)
        XCTAssertEqual(criticalOutcomes[0].skippedReason, "active-dictation")
        XCTAssertTrue(controller.isManagedByApp, "Active dictation must never be evicted under pressure")

        // In-flight inference count also protects the server even when app-level dictation flag is false.
        activeFlag.value = false
        controller.beginActiveInference()
        let inferenceOutcomes = governor.simulateMemoryPressure(.critical)
        XCTAssertEqual(inferenceOutcomes[0].evictedItems, 0)
        XCTAssertEqual(inferenceOutcomes[0].skippedReason, "active-dictation")
        XCTAssertTrue(controller.isManagedByApp)
        controller.endActiveInference()

        // Once idle, pressure eviction proceeds cleanly.
        let idleOutcomes = governor.simulateMemoryPressure(.warning)
        XCTAssertEqual(idleOutcomes[0].evictedItems, 1)
        XCTAssertFalse(controller.isManagedByApp)
    }

    func testInferenceStartingDuringTheIdleCheckIsNotKilledByMemoryPressure() async throws {
        let fixture = try makeWhisperLaunchFixture(port: 18_193)
        let probeCounter = ProbeCounter()
        let controllerBox = WeakControllerBox()
        let controller = WhisperServerController(
            binaryPathProvider: { fixture.scriptURL.path },
            modelDirectory: fixture.directory,
            artifactProvider: { _ in fixture.artifact },
            readinessProbe: { _, _ in probeCounter.next() > 1 },
            // Models an inference that begins between "is it idle?" and the stop: the app's
            // dictation flag still reads false, but a request has just been admitted.
            isDictationActiveProvider: {
                controllerBox.controller?.beginActiveInference()
                return false
            }
        )
        defer { controller.stopIfManaged() }

        let startResult = await controller.start(model: "fixture", endpoint: fixture.endpoint)
        guard case .success = startResult else {
            return XCTFail("Expected managed server to start, got \(startResult)")
        }
        controllerBox.controller = controller

        let governor = ResourceGovernor()
        let token = controller.registerWithResourceGovernor(governor)
        defer { governor.unregister(token) }

        let outcomes = governor.simulateMemoryPressure(.critical)
        XCTAssertEqual(outcomes.first?.evictedItems, 0)
        XCTAssertEqual(outcomes.first?.skippedReason, "active-dictation")
        XCTAssertTrue(controller.isManagedByApp, "an admitted inference must not lose its server")
    }

    private final class WeakControllerBox: @unchecked Sendable {
        weak var controller: WhisperServerController?
    }

    func testExternalUnmanagedWhisperServerIsUnaffectedByMemoryPressure() {
        let controller = WhisperServerController(
            binaryPathProvider: { nil },
            modelDirectory: FileManager.default.temporaryDirectory,
            artifactProvider: { _ in nil },
            readinessProbe: { _, _ in true },
            isDictationActiveProvider: { false }
        )
        XCTAssertFalse(controller.isManagedByApp)

        let governor = ResourceGovernor()
        let token = controller.registerWithResourceGovernor(governor)
        defer { governor.unregister(token) }

        let outcomes = governor.simulateMemoryPressure(.critical)
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0].evictedItems, 0)
        XCTAssertEqual(outcomes[0].skippedReason, "not-managed")
        XCTAssertFalse(controller.isManagedByApp)
    }

    // MARK: - Mach Snapshot & DiagnosticReport Redaction

    func testProcessResourceSnapshotCapturesMachMemoryAndThreadCPU() throws {
        let governor = ResourceGovernor()
        let summary = ProcessResourceSnapshot.capture(governor: governor)

        let memory = try XCTUnwrap(summary.memory, "Mach task_vm_info should succeed for current process")
        XCTAssertGreaterThan(memory.physFootprintBytes, 0)
        XCTAssertGreaterThan(memory.residentBytes, 0)

        let cpu = try XCTUnwrap(summary.cpu, "Mach task_threads should succeed for current process")
        XCTAssertGreaterThan(cpu.threadCount, 0)
        XCTAssertGreaterThanOrEqual(cpu.totalUserSeconds, 0)
        XCTAssertGreaterThanOrEqual(cpu.totalSystemSeconds, 0)

        let lines = summary.diagnosticLines()
        XCTAssertTrue(lines.contains { $0.contains("Memory (Mach task_vm_info): phys_footprint=") })
        XCTAssertTrue(lines.contains { $0.contains("CPU (Mach threads): threads=") })
        XCTAssertTrue(lines.contains { $0.contains("ResourceGovernor:") })
    }

    func testDiagnosticReportResourceSummaryRedactsPathsAndContainsZeroUserText() {
        let governor = ResourceGovernor()
        let sensitivePath = "/Users/alice/Private/secret-snippet.txt"
        let sensitiveSnippetText = "CONFIDENTIAL_SNIPPET_BODY_12345"

        let token = governor.register(
            name: sensitivePath,
            onPressure: { _ in
                ResourceGovernor.EvictionOutcome(
                    participantName: "redacted",
                    evictedItems: 0,
                    reclaimedBytesEstimate: 0
                )
            },
            metrics: {
                ResourceGovernor.ParticipantMetrics(
                    name: sensitivePath,
                    itemCount: 3,
                    estimatedBytes: 4_096,
                    state: "/tmp/\(sensitiveSnippetText)"
                )
            }
        )
        defer { governor.unregister(token) }

        let summary = ProcessResourceSnapshot.Summary(
            memory: ProcessResourceSnapshot.MemorySnapshot(
                physFootprintBytes: 24 * 1_024 * 1_024,
                residentBytes: 32 * 1_024 * 1_024,
                peakResidentBytes: 40 * 1_024 * 1_024,
                compressedBytes: 2 * 1_024 * 1_024
            ),
            cpu: ProcessResourceSnapshot.CPUSnapshot(
                threadCount: 6,
                totalUserSeconds: 1.25,
                totalSystemSeconds: 0.35,
                aggregateCPUUsagePercent: 1.4
            ),
            governor: governor.diagnosticsSnapshot()
        )

        let gate = DiagnosticReport.ExpandGateSnapshot(
            canUseAX: true,
            axTrusted: true,
            focusedAvailable: true,
            isSecureField: false,
            hasIMEMarkedText: false,
            shouldBlockExpand: false,
            blockReason: "ok"
        )
        let context = DiagnosticReport.Context(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            bundleID: "com.devtype.app",
            appPath: "/Applications/DevType.app",
            executablePath: "/Applications/DevType.app/Contents/MacOS/DevType",
            cdHash: nil,
            designatedRequirement: nil,
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
            tapRunning: true,
            engineEnabled: true,
            secureInputActive: false,
            displayStatus: "Status: Active",
            lastInjectOutcome: nil,
            frontmostAppName: "Notes",
            frontmostBundleID: "com.apple.Notes",
            frontmostPID: 100,
            mutedApps: [],
            expandGate: gate,
            siblingPaths: [],
            macOSVersion: "Version 15.0",
            appVersion: "1.0.0",
            resourceSummaryLines: summary.diagnosticLines()
        )

        let header = DiagnosticReport.formatHeader(context)
        XCTAssertTrue(header.contains("-- Process resources & governance (content-free) --"))
        XCTAssertTrue(header.contains("phys_footprint=24.00 MiB"))
        XCTAssertTrue(header.contains("threads=6"))
        XCTAssertTrue(header.contains("items=3; est_bytes=4096"))
        XCTAssertFalse(header.contains(sensitivePath), "Filesystem paths must never appear in resource summary")
        XCTAssertFalse(header.contains("alice"), "Username path segments must never appear in resource summary")
        XCTAssertFalse(header.contains(sensitiveSnippetText), "Snippet text must never appear in resource summary")
    }

    // MARK: - Helpers

    private struct WhisperLaunchFixture {
        let directory: URL
        let artifact: WhisperModelDownloadPolicy.Artifact
        let endpoint: URL
        let scriptURL: URL
    }

    private func makeWhisperLaunchFixture(port: Int) throws -> WhisperLaunchFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-governor-whisper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)

        try Data("abc".utf8).write(to: directory.appendingPathComponent("ggml-fixture.bin"))
        let scriptURL = directory.appendingPathComponent("fake-whisper-server.sh")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let artifact = WhisperModelDownloadPolicy.Artifact(
            sourceURL: try XCTUnwrap(URL(string: "https://huggingface.co/example/model.bin")),
            byteCount: 3,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/inference"))
        return WhisperLaunchFixture(
            directory: directory,
            artifact: artifact,
            endpoint: endpoint,
            scriptURL: scriptURL
        )
    }
}

private final class ProbeCounter: @unchecked Sendable {
    private let lock = UnfairLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = UnfairLock()
    private var storage: Bool

    init(_ initial: Bool) {
        storage = initial
    }

    var value: Bool {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
