import AVFoundation
import CoreAudio
import Foundation
import XCTest
@testable import ExpanderEngine

final class VoiceAudioArbitratorTests: XCTestCase {
    private var previousTracingObject: Any?
    private var previousSoundFeedbackObject: Any?
    private var temporaryDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        previousTracingObject = UserDefaults.standard.object(
            forKey: VoicePreferences.voiceTracingKey
        )
        previousSoundFeedbackObject = UserDefaults.standard.object(
            forKey: VoicePreferences.soundFeedbackKey
        )
    }

    override func tearDown() {
        if let previousTracingObject {
            UserDefaults.standard.set(previousTracingObject, forKey: VoicePreferences.voiceTracingKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VoicePreferences.voiceTracingKey)
        }
        if let previousSoundFeedbackObject {
            UserDefaults.standard.set(
                previousSoundFeedbackObject,
                forKey: VoicePreferences.soundFeedbackKey
            )
        } else {
            UserDefaults.standard.removeObject(forKey: VoicePreferences.soundFeedbackKey)
        }
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        super.tearDown()
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    private func makeDiagnosticsRecorder() throws -> VoiceDiagnosticsRecorder {
        let dir = try makeTempDirectory(prefix: "voice-arb-diag")
        return VoiceDiagnosticsRecorder(traceURL: dir.appendingPathComponent("voice-trace.jsonl"))
    }

    // MARK: - Test Doubles

    private final class MockOutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
        private let lock = NSLock()
        private var route: AudioDeviceRoute
        private var onChange: (@Sendable (AudioDeviceRoute) -> Void)?

        init(route: AudioDeviceRoute) {
            self.route = route
        }

        func defaultOutputDevice() -> AudioObjectID? {
            lock.withLock { route.deviceID }
        }

        func transportType(of device: AudioObjectID) -> UInt32? {
            lock.withLock { route.deviceID == device ? route.transportType : nil }
        }

        func currentOutputRoute() -> AudioDeviceRoute {
            lock.withLock { route }
        }

        func startObservingDefaultOutputChanges(
            _ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void
        ) {
            lock.withLock { self.onChange = onChange }
        }

        func stopObservingDefaultOutputChanges() {
            lock.withLock { self.onChange = nil }
        }

        func emitRouteChange(_ newRoute: AudioDeviceRoute) {
            let callback: (@Sendable (AudioDeviceRoute) -> Void)? = lock.withLock {
                route = newRoute
                return onChange
            }
            callback?(newRoute)
        }
    }

    private final class EventTimeline: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []

        func record(_ event: String) {
            lock.withLock { items.append(event) }
        }

        var events: [String] {
            lock.withLock { items }
        }
    }

    private actor AsyncGate {
        private var entered = false
        private var isOpen = false
        private var enterWaiters: [CheckedContinuation<Void, Never>] = []
        private var openWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            entered = true
            let waiters = enterWaiters
            enterWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { openWaiters.append($0) }
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { enterWaiters.append($0) }
        }

        func open() {
            isOpen = true
            let waiters = openWaiters
            openWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private final class SpySoundCuePlayer: VoiceSoundCuePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var playedCues: [VoiceSoundCue] = []
        private let timeline: EventTimeline?
        private let onPlay: (@Sendable (VoiceSoundCue) async -> Void)?

        init(
            timeline: EventTimeline? = nil,
            onPlay: (@Sendable (VoiceSoundCue) async -> Void)? = nil
        ) {
            self.timeline = timeline
            self.onPlay = onPlay
        }

        var cues: [VoiceSoundCue] {
            lock.withLock { playedCues }
        }

        func play(_ cue: VoiceSoundCue) async {
            lock.withLock { playedCues.append(cue) }
            timeline?.record("cue.\(cue.rawValue)")
            if let onPlay {
                await onPlay(cue)
            }
        }
    }

    private actor OrderedCaptureSpy: VoiceCaptureEngine {
        private let timeline: EventTimeline
        private let startFailure: VoiceFailure?
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var cancelCount = 0

        init(timeline: EventTimeline, startFailure: VoiceFailure? = nil) {
            self.timeline = timeline
            self.startFailure = startFailure
        }

        func setOnPCMBuffer(_ handler: (@Sendable (AVAudioPCMBuffer) -> Void)?) { _ = handler }
        func setOnAudioLevelUpdate(_ handler: (@Sendable (Float) -> Void)?) { _ = handler }
        func setOnInterruption(_ handler: (@Sendable (CaptureInterruption) -> Void)?) { _ = handler }

        func startCapture(sessionDirectory: URL) async throws {
            _ = sessionDirectory
            startCount += 1
            timeline.record("capture.start")
            if let startFailure { throw startFailure }
        }

        func stopCapture() async throws -> AudioArtifact {
            stopCount += 1
            timeline.record("capture.stop")
            return AudioArtifact(
                fileURL: URL(fileURLWithPath: "/dev/null"),
                frameCount: 16_000,
                durationSeconds: 1,
                byteCount: 64_000
            )
        }

        func cancelCapture() {
            cancelCount += 1
            timeline.record("capture.cancel")
        }
    }

    private final class FakeAudioInput: CaptureInput, @unchecked Sendable {
        let format: AVAudioFormat
        let stallBound: TimeInterval = 5
        private let lock = NSLock()
        private var pool: AudioBufferPool?
        private var onDeviceChange: (@Sendable () -> Void)?
        private var started = false

        init() throws {
            format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 1,
                interleaved: false
            ))
        }

        var wasStarted: Bool { lock.withLock { started } }

        func start(into pool: AudioBufferPool, onDeviceChange: @escaping @Sendable () -> Void) throws {
            lock.withLock {
                self.pool = pool
                self.onDeviceChange = onDeviceChange
                started = true
            }
        }

        func stop() {
            lock.withLock { pool = nil }
        }

        func deliver(chunks: Int) throws {
            guard let pool = lock.withLock({ pool }) else {
                XCTFail("delivered into stopped fake input")
                return
            }
            for index in 0..<chunks {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
                buffer.frameLength = 4_800
                if let channel = buffer.floatChannelData?[0] {
                    for frame in 0..<4_800 { channel[frame] = 0.2 }
                }
                XCTAssertTrue(pool.enqueue(buffer: buffer, sampleTime: Double(index * 4_800)))
            }
        }

        func simulateDeviceChange() {
            lock.withLock { pool = nil }
            lock.withLock { onDeviceChange }?()
        }
    }

    private final class InterruptionRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [CaptureInterruption] = []
        func append(_ reason: CaptureInterruption) { lock.withLock { items.append(reason) } }
        var values: [CaptureInterruption] { lock.withLock { items } }
    }

    private final class InputQueue: @unchecked Sendable {
        private let lock = NSLock()
        private let planned: [FakeAudioInput]
        private var index = 0

        init(_ planned: [FakeAudioInput]) {
            self.planned = planned
        }

        var openedCount: Int { lock.withLock { index } }

        func next() throws -> any CaptureInput {
            try lock.withLock {
                guard index < planned.count else {
                    throw VoiceFailure(
                        stage: .audioCapture,
                        code: .noMicrophone,
                        redactedDetail: "no more fake inputs"
                    )
                }
                defer { index += 1 }
                return planned[index]
            }
        }
    }

    // MARK: - Bounded Waits

    /// Thrown after a bounded wait has run out and failed the test, so the test stops instead of
    /// awaiting work that may never finish.
    private struct BoundedWaitTimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private final class BoundedOutcome<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Result<T, Error>?

        func set(_ outcome: Result<T, Error>) {
            lock.withLock { stored = outcome }
        }

        var value: Result<T, Error>? {
            lock.withLock { stored }
        }
    }

    /// Awaits `operation` for at most `seconds`. A wait that runs out fails the test with `context`
    /// and throws, so a lost wakeup in the arbitrator is reported as a failure instead of stalling
    /// the run. The operation runs in its own task and is polled: a task group would wait for a
    /// child parked on a continuation that ignores cancellation, which is the stall this reports.
    private func bounded<T>(
        _ what: String,
        within seconds: TimeInterval = 10,
        context: @autoclosure @escaping @Sendable () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let outcome = BoundedOutcome<T>()
        let worker = Task {
            do {
                outcome.set(.success(try await operation()))
            } catch {
                outcome.set(.failure(error))
            }
        }
        let deadline = Date().addingTimeInterval(seconds)
        while outcome.value == nil && Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        guard let finished = outcome.value else {
            worker.cancel()
            let message = "\(what) did not finish within \(seconds)s. \(context())"
            XCTFail(message, file: file, line: line)
            throw BoundedWaitTimedOut(description: message)
        }
        return try finished.get()
    }

    /// Waits until the arbitrator has recorded that `requester` is waiting for the channel. The
    /// arbitrator records the wait in the same actor turn in which it parks the request, so any
    /// call made on the arbitrator after this returns is handled after that request has queued.
    private func waitUntilQueued(
        _ requester: String,
        in recorder: VoiceDiagnosticsRecorder,
        within seconds: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let lines = recorder.read()?.split(separator: "\n") ?? []
            if lines.contains(where: { $0.contains("audio.leaseWait") && $0.contains(requester) }) {
                return
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let message = "\(requester) never recorded audio.leaseWait within \(seconds)s"
        XCTFail(message, file: file, line: line)
        throw BoundedWaitTimedOut(description: message)
    }

    // MARK: - Half-Duplex Lease Exclusion

    func testStartCuePlaysBeforeCaptureLeaseIsGranted() async throws {
        let timeline = EventTimeline()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(timeline: timeline)
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 10_000_000
        )

        let lease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: true
        )
        timeline.record("capture.granted")
        let isActive = await arbitrator.isCaptureLeaseActive
        XCTAssertTrue(isActive)
        XCTAssertEqual(timeline.events, ["cue.start", "capture.granted"])

        await arbitrator.releaseCaptureLease(lease)
        let isActiveAfterRelease = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(isActiveAfterRelease)
    }

    func testOutputCueRequestedDuringCaptureDefersUntilLeaseReleases() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let timeline = EventTimeline()
        let recorder = try makeDiagnosticsRecorder()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(timeline: timeline)
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: recorder,
            startCueSettlingNanoseconds: 0
        )

        let lease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        timeline.record("capture.active")

        let deferredCue = Task {
            await arbitrator.playCue(.finish)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(
            player.cues,
            [],
            "An in-app sound cue must not play while microphone capture holds the lease"
        )

        timeline.record("capture.releasing")
        await arbitrator.releaseCaptureLease(lease)
        try await bounded("deferred cue", context: "timeline=\(timeline.events)") {
            await deferredCue.value
        }

        XCTAssertEqual(
            timeline.events,
            ["capture.active", "capture.releasing", "cue.finish"]
        )
        let trace = try XCTUnwrap(recorder.read())
        XCTAssertTrue(trace.contains("audio.leaseWait"), "Expected lease wait diagnostic in trace")
    }

    // MARK: - Wireless Route Handling

    func testSharedBluetoothAndAirPlayRoutesSuppressStartCueAndLogDecision() async throws {
        VoicePreferences.isVoiceTracingEnabled = true

        for transport in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeAirPlay] {
            let recorder = try makeDiagnosticsRecorder()
            let inspector = MockOutputDeviceInspector(
                route: AudioDeviceRoute(deviceID: 42, transportType: transport)
            )
            let player = SpySoundCuePlayer()
            let arbitrator = VoiceAudioArbitrator(
                outputInspector: inspector,
                readInputRoute: {
                    AudioDeviceRoute(deviceID: 42, transportType: transport)
                },
                soundPlayer: player,
                diagnosticsRecorder: recorder,
                startCueSettlingNanoseconds: 0
            )

            let lease = try await arbitrator.acquireCaptureLease(
                for: SessionGeneration(rawValue: 1),
                playStartCue: true
            )
            XCTAssertEqual(
                player.cues,
                [],
                "Shared wireless transport must suppress the overlapping start cue"
            )
            let trace = try XCTUnwrap(recorder.read())
            XCTAssertTrue(trace.contains("audio.cueSuppressed"), "Expected cue suppression record")
            XCTAssertTrue(trace.contains("sharedWirelessTransport"), "Expected suppression reason")
            await arbitrator.releaseCaptureLease(lease)
        }
    }

    func testMixedBluetoothInputAndBuiltInOutputStillPlaysStartCue() async throws {
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer()
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 42, transportType: kAudioDeviceTransportTypeBluetooth)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let lease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: true
        )
        XCTAssertEqual(player.cues, [.start])
        await arbitrator.releaseCaptureLease(lease)
    }

    func testStartCueSettlingWindowIsBoundedUnder250ms() async throws {
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer()
        // Pass an intentionally oversized delay; the arbitrator must clamp it to <= 250 ms.
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 2_000_000_000
        )

        let start = DispatchTime.now().uptimeNanoseconds
        let lease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: true
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
        await arbitrator.releaseCaptureLease(lease)

        XCTAssertEqual(player.cues, [.start])
        XCTAssertLessThan(
            elapsedMs,
            600,
            "Oversized settling delay must be clamped to the 250 ms budget (actual \(elapsedMs) ms)"
        )
    }

    // MARK: - Output Hot-Swap Coalescing

    func testOutputHotSwapAndEngineConfigChangeCoalesceIntoSingleRebuild() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let recorder = try makeDiagnosticsRecorder()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(),
            diagnosticsRecorder: recorder,
            startCueSettlingNanoseconds: 0
        )

        let first = try FakeAudioInput()
        let second = try FakeAudioInput()
        let third = try FakeAudioInput()
        let queue = InputQueue([first, second, third])
        let capture = DurableVoiceCapture(
            makeInput: { try queue.next() },
            hasInputDevice: { true },
            routeChangeDebounceNanoseconds: 60_000_000,
            maximumRouteCoalesceWindowNanoseconds: 180_000_000
        )
        let interruptions = InterruptionRecorder()
        await capture.setOnInterruption { interruptions.append($0) }

        let sessionDir = try makeTempDirectory(prefix: "voice-arb-coalesce")
        let lease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false,
            onOutputRouteChange: { route in
                await capture.notifyOutputRouteChange(route)
            }
        )
        try await capture.startCapture(sessionDirectory: sessionDir)
        try first.deliver(chunks: 3)

        // Emit an output hot-swap followed immediately by an engine config change and another
        // output bounce inside the debounce window. All of it should coalesce into 1 rebuild.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 77, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        try await Task.sleep(nanoseconds: 15_000_000)
        first.simulateDeviceChange()
        try await Task.sleep(nanoseconds: 15_000_000)
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 77, transportType: kAudioDeviceTransportTypeBluetoothLE)
        )

        let deadline = Date().addingTimeInterval(10)
        while !second.wasStarted && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(second.wasStarted, "Expected DurableVoiceCapture to reopen after coalescing")
        try second.deliver(chunks: 3)

        let artifact = try await capture.stopCapture()
        await arbitrator.releaseCaptureLease(lease)

        XCTAssertEqual(interruptions.values, [], "Coalesced hot-swap must not trip .deviceChanged")
        XCTAssertEqual(queue.openedCount, 2, "Paired output+input transition must perform exactly one rebuild")
        XCTAssertEqual(artifact.frameCount, 2 * 3 * 1_600)
        let trace = try XCTUnwrap(recorder.read())
        XCTAssertTrue(trace.contains("audio.outputRouteChanged"))
    }

    // MARK: - Cancellation & Supersession Safety

    func testCancellingDuringStartCuePlaybackReleasesArbitratorForNextSession() async throws {
        let cueGate = AsyncGate()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(onPlay: { _ in
            await cueGate.enterAndWait()
        })
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let cancelledStart = Task {
            try await arbitrator.acquireCaptureLease(
                for: SessionGeneration(rawValue: 1),
                playStartCue: true
            )
        }
        try await bounded("start cue playback") { await cueGate.waitUntilEntered() }
        cancelledStart.cancel()
        await cueGate.open()

        do {
            _ = try await bounded("cancelled capture start") { try await cancelledStart.value }
            XCTFail("Cancelled start must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        let activeAfterCancel = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(activeAfterCancel, "Cancelled start must not leave a stale lease held")

        let nextLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 2),
            playStartCue: false
        )
        XCTAssertEqual(nextLease.generation, SessionGeneration(rawValue: 2))
        await arbitrator.releaseCaptureLease(nextLease)
    }

    // MARK: - Coordinator Integration

    func testCoordinatorPlaysStartCueBeforeCaptureAndFinishCueAfterStopCapture() async throws {
        VoicePreferences.isSoundFeedbackEnabled = true
        let timeline = EventTimeline()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(timeline: timeline)
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )
        let capture = OrderedCaptureSpy(timeline: timeline)
        let storeDir = try makeTempDirectory(prefix: "voice-arb-coord")
        let coordinator = VoiceSessionCoordinator(
            capture: capture,
            audioArbitrator: arbitrator,
            store: VoiceSessionStore(baseDirectory: storeDir)
        )
        let snapshot = VoiceFixtures.snapshot(generation: 1)
        let bag = SessionTaskBag(sessionID: snapshot.sessionID, generation: snapshot.generation)
        await coordinator.installTaskBagForTesting(bag)

        await coordinator.performStartAudioCapture(
            sessionDir: storeDir,
            snapshot: snapshot,
            generation: snapshot.generation,
            enableLiveRecognition: false
        )
        let activeDuringCapture = await arbitrator.isCaptureLeaseActive
        XCTAssertTrue(activeDuringCapture)

        await coordinator.performFinalizeAudioCapture(generation: snapshot.generation)
        let activeAfterFinalize = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(activeAfterFinalize)

        XCTAssertEqual(
            timeline.events,
            ["cue.start", "capture.start", "capture.stop", "cue.finish"]
        )
    }

    func testCoordinatorSupersessionReleasesPreviousLeaseAndStartsReplacementCleanly() async throws {
        VoicePreferences.isSoundFeedbackEnabled = false
        let timeline = EventTimeline()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(timeline: timeline),
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )
        let capture = OrderedCaptureSpy(timeline: timeline)
        let storeDir = try makeTempDirectory(prefix: "voice-arb-supersede")
        let coordinator = VoiceSessionCoordinator(
            capture: capture,
            audioArbitrator: arbitrator,
            store: VoiceSessionStore(baseDirectory: storeDir)
        )

        try await coordinator.startSession(
            snapshot: VoiceFixtures.snapshot(generation: 1),
            mode: .handsFree,
            enableLiveRecognition: false
        )
        let gen1Holder = await arbitrator.currentCaptureGeneration
        XCTAssertEqual(gen1Holder, SessionGeneration(rawValue: 1))

        try await coordinator.startSession(
            snapshot: VoiceFixtures.snapshot(generation: 2),
            mode: .handsFree,
            enableLiveRecognition: false
        )
        let gen2Holder = await arbitrator.currentCaptureGeneration
        XCTAssertEqual(gen2Holder, SessionGeneration(rawValue: 2))

        _ = await coordinator.cancelSession()
        let activeAfterCancel = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(activeAfterCancel)
    }

    // MARK: - Failure Cue & Cue Sounds

    private func makeCueCoordinator(
        player: SpySoundCuePlayer,
        capture: OrderedCaptureSpy
    ) throws -> (VoiceSessionCoordinator, VoiceAudioArbitrator) {
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: MockOutputDeviceInspector(
                route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
            ),
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )
        let coordinator = VoiceSessionCoordinator(
            capture: capture,
            audioArbitrator: arbitrator,
            store: VoiceSessionStore(baseDirectory: try makeTempDirectory(prefix: "voice-arb-failure"))
        )
        return (coordinator, arbitrator)
    }

    func testCaptureFailurePlaysTheFailureCueAfterTheMicrophoneIsReleased() async throws {
        VoicePreferences.isSoundFeedbackEnabled = true
        let timeline = EventTimeline()
        let cueGate = expectation(description: "failure cue")
        let player = SpySoundCuePlayer(timeline: timeline) { cue in
            if cue == .failure { cueGate.fulfill() }
        }
        let capture = OrderedCaptureSpy(
            timeline: timeline,
            startFailure: VoiceFailure(stage: .audioCapture, code: .noMicrophone)
        )
        let (coordinator, arbitrator) = try makeCueCoordinator(player: player, capture: capture)

        do {
            try await coordinator.startSession(
                snapshot: VoiceFixtures.snapshot(generation: 1),
                mode: .handsFree,
                enableLiveRecognition: false
            )
            XCTFail("The capture failure must surface")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.code, .noMicrophone)
        }

        await fulfillment(of: [cueGate], timeout: 10)
        XCTAssertEqual(player.cues, [.start, .failure])
        let leaseActive = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(leaseActive)
    }

    func testCancellingPlaysNoFailureCue() async throws {
        VoicePreferences.isSoundFeedbackEnabled = true
        let timeline = EventTimeline()
        let player = SpySoundCuePlayer(timeline: timeline)
        let (coordinator, _) = try makeCueCoordinator(
            player: player,
            capture: OrderedCaptureSpy(timeline: timeline)
        )
        try await coordinator.startSession(
            snapshot: VoiceFixtures.snapshot(generation: 1),
            mode: .handsFree,
            enableLiveRecognition: false
        )
        _ = await coordinator.discardSession()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(player.cues, [.start])
    }

    func testFailureCueCoversLostDictationsOnly() {
        for stage in [FailureStage.audioCapture, .audioFinalization, .recognition, .rawValidation] {
            XCTAssertTrue(VoiceSessionCoordinator.playsFailureCue(for: stage), "\(stage)")
        }
        for stage in [FailureStage.correction, .correctionValidation, .persistence, .delivery, .synthesis] {
            XCTAssertFalse(VoiceSessionCoordinator.playsFailureCue(for: stage), "\(stage)")
        }
    }

    func testEachCueHasItsOwnSoundAndFallsBackToTheAlertSound() async {
        XCTAssertEqual(
            Set(VoiceSoundCue.allCases.map(SystemSoundCuePlayer.soundName(for:))).count,
            VoiceSoundCue.allCases.count
        )

        func playedSounds(usesAlertSound: Bool, namedSoundPlays: Bool) async -> [String] {
            let timeline = EventTimeline()
            let player = SystemSoundCuePlayer(
                usesSystemAlertSound: { usesAlertSound },
                playNamedSound: { name in
                    timeline.record(name)
                    return namedSoundPlays
                },
                playAlertSound: { timeline.record("alert") }
            )
            await player.play(.start)
            return timeline.events
        }
        let distinct = await playedSounds(usesAlertSound: false, namedSoundPlays: true)
        XCTAssertEqual(distinct, ["Tink"])
        let fallback = await playedSounds(usesAlertSound: false, namedSoundPlays: false)
        XCTAssertEqual(fallback, ["Tink", "alert"])
        let alertOnly = await playedSounds(usesAlertSound: true, namedSoundPlays: true)
        XCTAssertEqual(alertOnly, ["alert"])
    }

    func testSystemAlertSoundPreferenceDefaultsOff() throws {
        let suite = "VoiceSoundCuePreferences.\(UUID().uuidString)"
        VoiceSoundCuePreferences.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            VoiceSoundCuePreferences.defaults.removePersistentDomain(forName: suite)
            VoiceSoundCuePreferences.defaults = .standard
        }
        XCTAssertFalse(VoiceSoundCuePreferences.usesSystemAlertSound)
        VoiceSoundCuePreferences.usesSystemAlertSound = true
        XCTAssertTrue(VoiceSoundCuePreferences.usesSystemAlertSound)
    }

    // MARK: - Speech Output Lease Arbitration & Route Forwarding

    func testAcquiringCaptureLeasePreemptsActiveOutputLeaseBeforeCaptureStarts() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let timeline = EventTimeline()
        let recorder = try makeDiagnosticsRecorder()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(timeline: timeline),
            diagnosticsRecorder: recorder,
            startCueSettlingNanoseconds: 0
        )

        let outputGen = SessionGeneration(rawValue: 10)
        let outputLease = try await arbitrator.acquireOutputLease(
            for: outputGen,
            onPreempt: { [arbitrator, timeline] in
                timeline.record("output.preempt")
                await arbitrator.releaseOutputLease(for: outputGen)
                timeline.record("output.released")
            }
        )
        let outputActiveBeforeCapture = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(outputActiveBeforeCapture)
        let currentOutGen = await arbitrator.currentOutputGeneration
        XCTAssertEqual(currentOutGen, outputLease.generation)

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 11),
            playStartCue: false
        )
        timeline.record("capture.granted")

        let outputActiveDuringCapture = await arbitrator.isOutputLeaseActive
        let captureActive = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(outputActiveDuringCapture)
        XCTAssertTrue(captureActive)
        XCTAssertEqual(
            timeline.events,
            ["output.preempt", "output.released", "capture.granted"]
        )

        await arbitrator.releaseCaptureLease(captureLease)
        let trace = try XCTUnwrap(recorder.read())
        XCTAssertTrue(trace.contains("audio.outputPreempted"), "Expected output preemption trace record")
    }

    func testOutputLeaseDefersWhileCaptureIsActiveAndResumesOrCancelsCleanly() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let timeline = EventTimeline()
        let recorder = try makeDiagnosticsRecorder()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(timeline: timeline),
            diagnosticsRecorder: recorder,
            startCueSettlingNanoseconds: 0
        )

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        timeline.record("capture.active")

        let cancelledOutputTask = Task {
            try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
        }
        let deferredOutputTask = Task {
            let lease = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 3))
            timeline.record("output.granted")
            return lease
        }

        try await Task.sleep(nanoseconds: 30_000_000)
        let outputActiveDuringCapture = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputActiveDuringCapture, "Output lease must defer while capture holds the lease")

        cancelledOutputTask.cancel()
        do {
            _ = try await bounded("cancelled output request") { try await cancelledOutputTask.value }
            XCTFail("Cancelled deferred output lease must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        timeline.record("capture.releasing")
        await arbitrator.releaseCaptureLease(captureLease)
        let outputLease = try await bounded("deferred output lease", context: "timeline=\(timeline.events)") {
            try await deferredOutputTask.value
        }
        XCTAssertEqual(outputLease.generation, SessionGeneration(rawValue: 3))
        XCTAssertEqual(
            timeline.events,
            ["capture.active", "capture.releasing", "output.granted"]
        )

        await arbitrator.releaseOutputLease(outputLease)
        let outputActiveAfterRelease = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputActiveAfterRelease)

        let trace = try XCTUnwrap(recorder.read())
        XCTAssertTrue(trace.contains("audio.leaseWait"), "Expected lease wait diagnostic in trace")
    }

    func testOutputRouteChangesForwardToActiveOutputLeaseWithoutActiveCapture() async throws {
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(),
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        actor RouteCollector {
            private(set) var routes: [AudioDeviceRoute] = []
            func append(_ route: AudioDeviceRoute) { routes.append(route) }
        }
        let collector = RouteCollector()

        let outputLease = try await arbitrator.acquireOutputLease(
            for: SessionGeneration(rawValue: 1),
            onOutputRouteChange: { route in
                await collector.append(route)
            }
        )
        let captureActive = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(captureActive)

        let bluetoothRoute = AudioDeviceRoute(
            deviceID: 88,
            transportType: kAudioDeviceTransportTypeBluetooth
        )
        inspector.emitRouteChange(bluetoothRoute)

        let deadline = Date().addingTimeInterval(10)
        while await collector.routes.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let received = await collector.routes
        XCTAssertEqual(received, [bluetoothRoute])
        await arbitrator.releaseOutputLease(outputLease)
    }

    func testStrandedOutputLeaseIsReclaimedSoPreemptionAndCaptureNeverHang() async throws {
        let recorder = try makeDiagnosticsRecorder()
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: MockOutputDeviceInspector(
                route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
            ),
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(timeline: EventTimeline()),
            diagnosticsRecorder: recorder,
            startCueSettlingNanoseconds: 0
        )

        // An owner that is gone: its weak preempt handler is a no-op, so it never releases.
        _ = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 1), onPreempt: {})
        let preemptDone = StrandedLeaseFlag()
        let preempt = Task {
            await arbitrator.preemptActiveOutput(reason: "test")
            preemptDone.set()
        }
        let preemptFinished = await waitForFlag(preemptDone, seconds: 2)
        preempt.cancel()
        XCTAssertTrue(preemptFinished, "preemptActiveOutput must not wait forever on a stranded output lease")
        let leaseAfterPreempt = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseAfterPreempt)
        // Without reclamation the stranded lease would also block the next output request forever.
        guard preemptFinished, !leaseAfterPreempt else { return }

        _ = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
        let captureDone = StrandedLeaseFlag()
        let capture = Task {
            let lease = try await arbitrator.acquireCaptureLease(
                for: SessionGeneration(rawValue: 3),
                playStartCue: false
            )
            captureDone.set()
            await arbitrator.releaseCaptureLease(lease)
        }
        let captureFinished = await waitForFlag(captureDone, seconds: 2)
        capture.cancel()
        XCTAssertTrue(captureFinished, "Capture must not wait forever on a stranded output lease")
    }

    // MARK: - Channel State Machine Invariants

    func testOutputLeaseWaitsDuringStartCueAndSettlingAndCaptureRetainsOwnership() async throws {
        let timeline = EventTimeline()
        let startCueGate = AsyncGate()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(
            timeline: timeline,
            onPlay: { cue in
                if cue == .start {
                    await startCueGate.enterAndWait()
                }
            }
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 40_000_000
        )

        let captureTask = Task {
            let lease = try await arbitrator.acquireCaptureLease(
                for: SessionGeneration(rawValue: 1),
                playStartCue: true
            )
            timeline.record("capture.granted")
            return lease
        }

        try await bounded("start cue playback") { await startCueGate.waitUntilEntered() }

        let outputTask = Task {
            let lease = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
            timeline.record("output.granted")
            return lease
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        let outputActiveDuringStartCue = await arbitrator.isOutputLeaseActive
        let captureActiveDuringStartCue = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(
            outputActiveDuringStartCue,
            "Speech output lease must wait while dictation is playing its start cue"
        )
        XCTAssertFalse(
            captureActiveDuringStartCue,
            "Capture lease must not be reported active before start cue and settling complete"
        )

        await startCueGate.open()
        let captureLease = try await bounded("capture lease after start cue", context: "timeline=\(timeline.events)") {
            try await captureTask.value
        }
        let captureActiveAfterStartCue = await arbitrator.isCaptureLeaseActive
        let outputActiveDuringCapture = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(
            captureActiveAfterStartCue,
            "Capture must transition straight from start cue into active capture without losing ownership"
        )
        XCTAssertFalse(
            outputActiveDuringCapture,
            "Speech output lease must not acquire ownership during settling or active capture"
        )

        try await Task.sleep(nanoseconds: 20_000_000)
        let outputStillDeferred = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputStillDeferred)

        timeline.record("capture.releasing")
        await arbitrator.releaseCaptureLease(captureLease)

        let outputLease = try await bounded("deferred output lease", context: "timeline=\(timeline.events)") {
            try await outputTask.value
        }
        XCTAssertEqual(outputLease.generation, SessionGeneration(rawValue: 2))
        XCTAssertEqual(
            timeline.events,
            ["cue.start", "capture.granted", "capture.releasing", "output.granted"]
        )
        await arbitrator.releaseOutputLease(outputLease)
    }

    func testDeferredOutputLeaseWaitsUntilFinishCueCompletes() async throws {
        let timeline = EventTimeline()
        let finishCueGate = AsyncGate()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(
            timeline: timeline,
            onPlay: { cue in
                if cue == .finish {
                    await finishCueGate.enterAndWait()
                }
            }
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        timeline.record("capture.active")

        let deferredOutputTask = Task {
            let lease = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
            timeline.record("output.granted")
            return lease
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        let outputActiveDuringCapture = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputActiveDuringCapture)

        let releaseTask = Task {
            await arbitrator.releaseCaptureLease(captureLease, playFinishCue: true)
        }
        try await bounded("finish cue playback") { await finishCueGate.waitUntilEntered() }
        try await Task.sleep(nanoseconds: 20_000_000)

        let captureActiveDuringFinishCue = await arbitrator.isCaptureLeaseActive
        let outputActiveDuringFinishCue = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(captureActiveDuringFinishCue)
        XCTAssertFalse(
            outputActiveDuringFinishCue,
            "Deferred output lease must wait until the capture finish cue completes"
        )

        timeline.record("cue.finish.completing")
        await finishCueGate.open()
        try await bounded("capture release with finish cue") { await releaseTask.value }

        let outputLease = try await bounded("deferred output lease", context: "timeline=\(timeline.events)") {
            try await deferredOutputTask.value
        }
        XCTAssertEqual(outputLease.generation, SessionGeneration(rawValue: 2))
        XCTAssertEqual(
            timeline.events,
            ["capture.active", "cue.finish", "cue.finish.completing", "output.granted"]
        )
        await arbitrator.releaseOutputLease(outputLease)

        // Verify the generation-based releaseCaptureLease overload also holds the channel during finish cue.
        let generationFinishGate = AsyncGate()
        let generationTimeline = EventTimeline()
        let generationArbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(
                timeline: generationTimeline,
                onPlay: { cue in
                    if cue == .finish {
                        await generationFinishGate.enterAndWait()
                    }
                }
            ),
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let gen = SessionGeneration(rawValue: 3)
        _ = try await generationArbitrator.acquireCaptureLease(for: gen, playStartCue: false)
        generationTimeline.record("capture.active")

        let genOutputTask = Task {
            let lease = try await generationArbitrator.acquireOutputLease(
                for: SessionGeneration(rawValue: 4)
            )
            generationTimeline.record("output.granted")
            return lease
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        let genReleaseTask = Task {
            await generationArbitrator.releaseCaptureLease(for: gen, playFinishCue: true)
        }
        try await bounded("generation finish cue playback") { await generationFinishGate.waitUntilEntered() }
        try await Task.sleep(nanoseconds: 20_000_000)

        let genOutputActiveDuringFinish = await generationArbitrator.isOutputLeaseActive
        XCTAssertFalse(
            genOutputActiveDuringFinish,
            "Generation-based releaseCaptureLease must hold the channel until finish cue completes"
        )

        generationTimeline.record("cue.finish.completing")
        await generationFinishGate.open()
        try await bounded("generation capture release with finish cue") { await genReleaseTask.value }

        let genOutputLease = try await bounded(
            "generation deferred output lease",
            context: "timeline=\(generationTimeline.events)"
        ) {
            try await genOutputTask.value
        }
        XCTAssertEqual(
            generationTimeline.events,
            ["capture.active", "cue.finish", "cue.finish.completing", "output.granted"]
        )
        await generationArbitrator.releaseOutputLease(genOutputLease)
    }

    func testCancellingDuringStartCuePlaybackUnwindsToIdleForWaitingOutputLease() async throws {
        let cueGate = AsyncGate()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(onPlay: { _ in
            await cueGate.enterAndWait()
        })
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let cancelledCapture = Task {
            try await arbitrator.acquireCaptureLease(
                for: SessionGeneration(rawValue: 1),
                playStartCue: true
            )
        }
        try await bounded("start cue playback") { await cueGate.waitUntilEntered() }

        let waitingOutput = Task {
            try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        let outputActiveBeforeCancel = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(
            outputActiveBeforeCancel,
            "Waiting output lease must not start while capture startup cue is active"
        )

        cancelledCapture.cancel()
        await cueGate.open()

        do {
            _ = try await bounded("cancelled capture start") { try await cancelledCapture.value }
            XCTFail("Cancelled capture startup must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        let outputLease = try await bounded("waiting output lease") { try await waitingOutput.value }
        XCTAssertEqual(outputLease.generation, SessionGeneration(rawValue: 2))
        let outputActiveAfterCancel = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(outputActiveAfterCancel)
        await arbitrator.releaseOutputLease(outputLease)

        let nextCaptureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 3),
            playStartCue: false
        )
        XCTAssertEqual(nextCaptureLease.generation, SessionGeneration(rawValue: 3))
        await arbitrator.releaseCaptureLease(nextCaptureLease)
    }

    // MARK: - Grant Order

    private func makeOrderingArbitrator(
        timeline: EventTimeline,
        recorder: VoiceDiagnosticsRecorder,
        onPlay: (@Sendable (VoiceSoundCue) async -> Void)? = nil
    ) -> (VoiceAudioArbitrator, SpySoundCuePlayer) {
        let player = SpySoundCuePlayer(timeline: timeline, onPlay: onPlay)
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: MockOutputDeviceInspector(
                route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
            ),
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: recorder,
            startCueSettlingNanoseconds: 0
        )
        return (arbitrator, player)
    }

    func testCueQueuedDuringCaptureIsGrantedBeforeALaterSpeechOutputRequest() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let timeline = EventTimeline()
        let recorder = try makeDiagnosticsRecorder()
        let (arbitrator, player) = makeOrderingArbitrator(timeline: timeline, recorder: recorder)

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        timeline.record("capture.active")

        // The later request runs at a higher priority, so the actor resumes it first whenever both are
        // woken together. Grant order must come from the order of the requests, not from that.
        let cueTask = Task(priority: .utility) {
            await arbitrator.playCue(.finish)
        }
        try await waitUntilQueued("requester=cue.finish", in: recorder)
        let outputTask = Task(priority: .userInitiated) {
            let lease = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
            timeline.record("output.granted")
            return lease
        }
        try await waitUntilQueued("requester=output generation=2", in: recorder)

        timeline.record("capture.releasing")
        await arbitrator.releaseCaptureLease(captureLease)

        // The cue asked first. It must play now, not after a speech lease that asked later has ended.
        try await bounded("cue queued before the output request", context: "timeline=\(timeline.events)") {
            await cueTask.value
        }
        let outputLease = try await bounded("output request queued after the cue", context: "timeline=\(timeline.events)") {
            try await outputTask.value
        }
        await arbitrator.releaseOutputLease(outputLease)

        XCTAssertEqual(
            timeline.events,
            ["capture.active", "capture.releasing", "cue.finish", "output.granted"]
        )
        XCTAssertEqual(player.cues, [.finish])
    }

    func testQueuedCaptureIsGrantedAheadOfAnEarlierQueuedSpeechOutputRequest() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let timeline = EventTimeline()
        let recorder = try makeDiagnosticsRecorder()
        let standaloneGate = AsyncGate()
        let (arbitrator, _) = makeOrderingArbitrator(timeline: timeline, recorder: recorder)

        let standaloneTask = Task {
            await arbitrator.requestAudioOutput(label: "standalone.test") {
                timeline.record("standalone.begin")
                await standaloneGate.enterAndWait()
                timeline.record("standalone.end")
            }
        }
        try await bounded("standalone output start") { await standaloneGate.waitUntilEntered() }

        // As above, the request that must wait runs at the higher priority.
        let outputTask = Task(priority: .userInitiated) {
            let lease = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
            timeline.record("output.granted")
            return lease
        }
        try await waitUntilQueued("requester=output generation=2", in: recorder)
        let captureTask = Task(priority: .utility) {
            let lease = try await arbitrator.acquireCaptureLease(
                for: SessionGeneration(rawValue: 3),
                playStartCue: false
            )
            timeline.record("capture.granted")
            return lease
        }
        try await waitUntilQueued("requester=capture generation=3", in: recorder)

        await standaloneGate.open()
        try await bounded("standalone output") { await standaloneTask.value }

        // Dictation outranks queued output, so the microphone opens before speech that asked earlier.
        let captureLease = try await bounded("queued capture", context: "timeline=\(timeline.events)") {
            try await captureTask.value
        }
        let outputActiveDuringCapture = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputActiveDuringCapture, "Speech output must not be granted while capture holds the lease")

        await arbitrator.releaseCaptureLease(captureLease)
        let outputLease = try await bounded("queued output after capture", context: "timeline=\(timeline.events)") {
            try await outputTask.value
        }
        await arbitrator.releaseOutputLease(outputLease)

        XCTAssertEqual(
            timeline.events,
            ["standalone.begin", "standalone.end", "capture.granted", "output.granted"]
        )
    }

    func testCancelledRequestAtTheFrontOfTheQueuePassesTheChannelToTheNextRequest() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let timeline = EventTimeline()
        let recorder = try makeDiagnosticsRecorder()
        let (arbitrator, player) = makeOrderingArbitrator(timeline: timeline, recorder: recorder)

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        let firstOutput = Task {
            try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
        }
        try await waitUntilQueued("requester=output generation=2", in: recorder)
        let cueTask = Task {
            await arbitrator.playCue(.finish)
        }
        try await waitUntilQueued("requester=cue.finish", in: recorder)

        // Cancel the front request and release straight away, so the release can pick a request that
        // is cancelled but has not withdrawn yet. Whether it takes the channel before it sees the
        // cancellation or declines it, the request behind it must still be served.
        firstOutput.cancel()
        await arbitrator.releaseCaptureLease(captureLease)

        let firstOutcome = try await bounded("cancelled front request") { await firstOutput.result }
        if case .success(let lease) = firstOutcome {
            await arbitrator.releaseOutputLease(lease)
        }
        try await bounded("cue behind the cancelled request", context: "timeline=\(timeline.events)") {
            await cueTask.value
        }
        XCTAssertEqual(player.cues, [.finish])

        let nextCapture = try await bounded("capture after the queue drains") {
            try await arbitrator.acquireCaptureLease(for: SessionGeneration(rawValue: 3), playStartCue: false)
        }
        await arbitrator.releaseCaptureLease(nextCapture)
    }

    func testRequestCancelledOnceItIsDueNextWakesTheRequestBehindIt() async throws {
        VoicePreferences.isVoiceTracingEnabled = true
        let timeline = EventTimeline()
        let recorder = try makeDiagnosticsRecorder()
        let preemptGate = AsyncGate()
        let (arbitrator, player) = makeOrderingArbitrator(timeline: timeline, recorder: recorder)

        // The speech owner's preempt handler blocks, so the capture request stays inside preemption.
        let speechLease = try await arbitrator.acquireOutputLease(
            for: SessionGeneration(rawValue: 1),
            onPreempt: { await preemptGate.enterAndWait() }
        )
        let captureTask = Task {
            try await arbitrator.acquireCaptureLease(for: SessionGeneration(rawValue: 2), playStartCue: false)
        }
        try await bounded("capture preempting speech") { await preemptGate.waitUntilEntered() }

        // The owner releases on its own: the channel is idle and the queued capture is due next, but it
        // is still inside the preempt handler. A cue asking now must queue behind it.
        await arbitrator.releaseOutputLease(speechLease)
        let cueTask = Task {
            await arbitrator.playCue(.finish)
        }
        try await waitUntilQueued("requester=cue.finish", in: recorder)

        // The capture comes back to an idle channel it is due to take, sees it was cancelled, and
        // gives up its place. Nothing else will make the channel idle again, so unless giving up its
        // place wakes the cue, the cue waits forever.
        captureTask.cancel()
        await preemptGate.open()
        do {
            _ = try await bounded("cancelled capture") { try await captureTask.value }
            XCTFail("A capture request cancelled before it took the channel must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        try await bounded("cue behind the withdrawn capture", context: "timeline=\(timeline.events)") {
            await cueTask.value
        }
        XCTAssertEqual(player.cues, [.finish])
        let captureActive = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(captureActive)
    }

    func testStandaloneRequestAudioOutputAndPlayCueDeferDuringCaptureAndExecuteAfterRelease() async throws {
        let timeline = EventTimeline()
        let standaloneGate = AsyncGate()
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let player = SpySoundCuePlayer(timeline: timeline)
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: player,
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        timeline.record("capture.active")

        let standaloneTask = Task {
            await arbitrator.requestAudioOutput(label: "standalone.test") {
                timeline.record("standalone.begin")
                await standaloneGate.enterAndWait()
                timeline.record("standalone.end")
            }
        }
        let cueTask = Task {
            await arbitrator.playCue(.finish)
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(
            timeline.events,
            ["capture.active"],
            "Standalone audio output and playCue must both defer while capture is active"
        )

        timeline.record("capture.releasing")
        await arbitrator.releaseCaptureLease(captureLease)

        try await bounded("standalone output start", context: "timeline=\(timeline.events)") {
            await standaloneGate.waitUntilEntered()
        }
        // While standalone output holds the channel, a new output lease must wait until it finishes.
        let outputAfterStandaloneTask = Task {
            let lease = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
            timeline.record("output.granted")
            return lease
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        let outputActiveDuringStandalone = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(
            outputActiveDuringStandalone,
            "Speech output lease must not overlap standalone audio output"
        )

        await standaloneGate.open()
        try await bounded("standalone output", context: "timeline=\(timeline.events)") {
            await standaloneTask.value
        }
        // The cue queued while capture held the channel, before the output lease was requested, so it
        // must not wait for that later output lease to be released.
        try await bounded("deferred cue", context: "timeline=\(timeline.events)") {
            await cueTask.value
        }
        let outputLease = try await bounded("output lease after standalone", context: "timeline=\(timeline.events)") {
            try await outputAfterStandaloneTask.value
        }
        await arbitrator.releaseOutputLease(outputLease)

        let events = timeline.events
        let releaseIndex = try XCTUnwrap(events.firstIndex(of: "capture.releasing"))
        let standaloneBeginIndex = try XCTUnwrap(events.firstIndex(of: "standalone.begin"))
        let standaloneEndIndex = try XCTUnwrap(events.firstIndex(of: "standalone.end"))
        let cueIndex = try XCTUnwrap(events.firstIndex(of: "cue.finish"))
        let outputIndex = try XCTUnwrap(events.firstIndex(of: "output.granted"))

        XCTAssertLessThan(releaseIndex, standaloneBeginIndex)
        XCTAssertLessThan(releaseIndex, cueIndex)
        XCTAssertLessThan(standaloneBeginIndex, standaloneEndIndex)
        XCTAssertLessThan(standaloneEndIndex, outputIndex)
        XCTAssertEqual(player.cues, [.finish])
    }

    private final class StrandedLeaseFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    private func waitForFlag(_ flag: StrandedLeaseFlag, seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !flag.isSet && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return flag.isSet
    }

    func testCurrentOutputRouteQueriesInspectorAndPersistentObserverReceivesIdleChanges() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let inspector = MockOutputDeviceInspector(route: builtIn)
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(),
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let initialRoute = await arbitrator.currentOutputRoute()
        XCTAssertEqual(initialRoute, builtIn)

        actor RouteCollector {
            private(set) var routes: [AudioDeviceRoute] = []
            func append(_ route: AudioDeviceRoute) { routes.append(route) }
        }
        let collector = RouteCollector()
        let observerID = await arbitrator.addOutputRouteObserver { route in
            await collector.append(route)
        }

        let outputActive = await arbitrator.isOutputLeaseActive
        let captureActive = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(outputActive)
        XCTAssertFalse(captureActive)

        let bluetooth = AudioDeviceRoute(deviceID: 42, transportType: kAudioDeviceTransportTypeBluetooth)
        inspector.emitRouteChange(bluetooth)

        let deadline = Date().addingTimeInterval(10)
        while await collector.routes.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let delivered = await collector.routes
        XCTAssertEqual(delivered, [bluetooth])
        let updatedRoute = await arbitrator.currentOutputRoute()
        XCTAssertEqual(updatedRoute, bluetooth)

        await arbitrator.removeOutputRouteObserver(observerID)
        let usb = AudioDeviceRoute(deviceID: 55, transportType: kAudioDeviceTransportTypeUSB)
        inspector.emitRouteChange(usb)
        try await Task.sleep(nanoseconds: 40_000_000)

        let afterRemoval = await collector.routes
        XCTAssertEqual(afterRemoval, [bluetooth], "Removed persistent observer must not receive further updates")
    }

    func testOutputRouteChangesDeliverInFIFOOrderAcrossRapidNilThenValidBurst() async throws {
        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let nilRoute = AudioDeviceRoute(deviceID: nil, transportType: nil)
        let usb = AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeUSB)
        let bluetooth = AudioDeviceRoute(deviceID: 30, transportType: kAudioDeviceTransportTypeBluetooth)
        let thunderbolt = AudioDeviceRoute(deviceID: 40, transportType: kAudioDeviceTransportTypeThunderbolt)

        let inspector = MockOutputDeviceInspector(route: builtIn)
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SpySoundCuePlayer(),
            diagnosticsRecorder: try makeDiagnosticsRecorder(),
            startCueSettlingNanoseconds: 0
        )

        let firstEventGate = AsyncGate()
        actor RouteCollector {
            private(set) var routes: [AudioDeviceRoute] = []
            func append(_ route: AudioDeviceRoute) { routes.append(route) }
        }
        let collector = RouteCollector()

        let observerID = await arbitrator.addOutputRouteObserver { route in
            if route.deviceID == nil {
                await firstEventGate.enterAndWait()
            }
            await collector.append(route)
        }

        // Emit a nil-device route that suspends the observer, then burst valid routes immediately.
        inspector.emitRouteChange(nilRoute)
        await firstEventGate.waitUntilEntered()

        inspector.emitRouteChange(builtIn)
        inspector.emitRouteChange(usb)
        inspector.emitRouteChange(bluetooth)

        // Subsequent routes must wait behind the gated nil event rather than overtaking it.
        try await Task.sleep(nanoseconds: 25_000_000)
        let deliveredWhileGated = await collector.routes
        XCTAssertEqual(deliveredWhileGated, [], "Newer routes must not overtake an in-flight earlier route")

        await firstEventGate.open()

        let deadline = Date().addingTimeInterval(10)
        while await collector.routes.count < 4 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let delivered = await collector.routes
        XCTAssertEqual(
            delivered,
            [nilRoute, builtIn, usb, bluetooth],
            "Output route callbacks must be delivered in strict FIFO order"
        )

        // Stopping and restarting observation must create a fresh stream and deliver subsequent events.
        await arbitrator.stopObservingOutputChanges()
        await arbitrator.startObservingOutputChanges()
        inspector.emitRouteChange(thunderbolt)

        let restartDeadline = Date().addingTimeInterval(10)
        while await collector.routes.count < 5 && Date() < restartDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let deliveredAfterRestart = await collector.routes
        XCTAssertEqual(
            deliveredAfterRestart,
            [nilRoute, builtIn, usb, bluetooth, thunderbolt],
            "Restarting output observation must continue delivering route changes without dropping callbacks"
        )

        await arbitrator.removeOutputRouteObserver(observerID)
        await arbitrator.stopObservingOutputChanges()
    }

    func testArbitratorDeallocatesCleanlyWhileObservingOutputChanges() async throws {
        let inspector = MockOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let recorder = try makeDiagnosticsRecorder()

        weak var weakArbitrator: VoiceAudioArbitrator?
        do {
            let ephemeral = VoiceAudioArbitrator(
                outputInspector: inspector,
                readInputRoute: {
                    AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
                },
                soundPlayer: SpySoundCuePlayer(),
                diagnosticsRecorder: recorder,
                startCueSettlingNanoseconds: 0
            )
            weakArbitrator = ephemeral
            await ephemeral.startObservingOutputChanges()
        }

        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(weakArbitrator, "Output route consumer task must not retain VoiceAudioArbitrator")

        // Emitting a route change after deallocation must be a safe no-op.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 77, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        try await Task.sleep(nanoseconds: 25_000_000)
    }
}
