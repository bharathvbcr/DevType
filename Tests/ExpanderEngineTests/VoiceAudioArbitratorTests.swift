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
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var cancelCount = 0

        init(timeline: EventTimeline) {
            self.timeline = timeline
        }

        func setOnPCMBuffer(_ handler: (@Sendable (AVAudioPCMBuffer) -> Void)?) { _ = handler }
        func setOnAudioLevelUpdate(_ handler: (@Sendable (Float) -> Void)?) { _ = handler }
        func setOnInterruption(_ handler: (@Sendable (CaptureInterruption) -> Void)?) { _ = handler }

        func startCapture(sessionDirectory: URL) async throws {
            _ = sessionDirectory
            startCount += 1
            timeline.record("capture.start")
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
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
                buffer.frameLength = 4800
                if let channel = buffer.floatChannelData?[0] {
                    for frame in 0..<4800 { channel[frame] = 0.2 }
                }
                XCTAssertTrue(pool.enqueue(buffer: buffer, sampleTime: Double(index * 4800)))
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
        await deferredCue.value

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

        let deadline = Date().addingTimeInterval(3)
        while !second.wasStarted && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(second.wasStarted, "Expected DurableVoiceCapture to reopen after coalescing")
        try second.deliver(chunks: 3)

        let artifact = try await capture.stopCapture()
        await arbitrator.releaseCaptureLease(lease)

        XCTAssertEqual(interruptions.values, [], "Coalesced hot-swap must not trip .deviceChanged")
        XCTAssertEqual(queue.openedCount, 2, "Paired output+input transition must perform exactly one rebuild")
        XCTAssertEqual(artifact.frameCount, 2 * 3 * 1600)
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
        await cueGate.waitUntilEntered()
        cancelledStart.cancel()
        await cueGate.open()

        do {
            _ = try await cancelledStart.value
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

    // MARK: - Output Lease Arbitration & Route Forwarding

    private final class FakeSpeechOutputSynthesizer: SpeechOutputSynthesizing, @unchecked Sendable {
        private final class UtteranceToken {}

        private let lock = NSLock()
        private var completionHandler: (@Sendable (ObjectIdentifier) -> Void)?
        private var spokenTextsStorage: [String] = []
        private var stopCountStorage = 0
        private var activeTokens: [UtteranceToken] = []

        var onUtteranceCompleted: (@Sendable (ObjectIdentifier) -> Void)? {
            get { lock.withLock { completionHandler } }
            set { lock.withLock { completionHandler = newValue } }
        }

        var spokenTexts: [String] {
            lock.withLock { spokenTextsStorage }
        }

        var stopCount: Int {
            lock.withLock { stopCountStorage }
        }

        func availableVoices() -> [SpeechVoiceDescriptor] { [] }

        @discardableResult
        func speak(_ text: String, configuration: SpeechOutputConfiguration) -> ObjectIdentifier {
            _ = configuration
            let token = UtteranceToken()
            lock.withLock {
                spokenTextsStorage.append(text)
                activeTokens.append(token)
            }
            return ObjectIdentifier(token)
        }

        func stopImmediately() {
            lock.withLock {
                stopCountStorage += 1
            }
        }

        func simulateFinishLatest() {
            let (token, handler): (UtteranceToken?, (@Sendable (ObjectIdentifier) -> Void)?) = lock.withLock {
                (activeTokens.last, completionHandler)
            }
            if let token {
                handler?(ObjectIdentifier(token))
            }
        }
    }

    func testOutputLeaseAcquisitionAndRelease() async throws {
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

        let lease = try await arbitrator.acquireOutputLease(
            label: "testSpeech",
            onPreempt: {}
        )
        let isActive = await arbitrator.isOutputLeaseActive
        let label = await arbitrator.currentOutputLeaseLabel
        XCTAssertTrue(isActive)
        XCTAssertEqual(label, "testSpeech")

        await arbitrator.releaseOutputLease(lease)
        let isActiveAfterRelease = await arbitrator.isOutputLeaseActive
        let labelAfterRelease = await arbitrator.currentOutputLeaseLabel
        XCTAssertFalse(isActiveAfterRelease)
        XCTAssertNil(labelAfterRelease)
    }

    func testCaptureLeasePreemptsActiveOutputLeaseAndWaitsForRelease() async throws {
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

        final class LeaseBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: VoiceAudioArbitrator.OutputLease?
            func set(_ lease: VoiceAudioArbitrator.OutputLease) { lock.withLock { value = lease } }
            func get() -> VoiceAudioArbitrator.OutputLease? { lock.withLock { value } }
        }
        let leaseBox = LeaseBox()
        let preemptGate = AsyncGate()

        let outputLease = try await arbitrator.acquireOutputLease(
            label: "speechSynthesisCoordinator",
            onPreempt: {
                timeline.record("output.preemptStart")
                await preemptGate.enterAndWait()
                if let lease = leaseBox.get() {
                    await arbitrator.releaseOutputLease(lease)
                }
                timeline.record("output.released")
            }
        )
        leaseBox.set(outputLease)

        let captureTask = Task {
            let lease = try await arbitrator.acquireCaptureLease(
                for: SessionGeneration(rawValue: 1),
                playStartCue: false
            )
            timeline.record("capture.granted")
            return lease
        }

        await preemptGate.waitUntilEntered()
        let captureActiveBeforeRelease = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(
            captureActiveBeforeRelease,
            "Capture must wait until the preempted output lease is released"
        )

        await preemptGate.open()
        let captureLease = try await captureTask.value
        let outputActiveAfterCapture = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputActiveAfterCapture)
        XCTAssertEqual(
            timeline.events,
            ["output.preemptStart", "output.released", "capture.granted"]
        )

        await arbitrator.releaseCaptureLease(captureLease)
        let trace = try XCTUnwrap(recorder.read())
        XCTAssertTrue(trace.contains("audio.outputPreempted"))
    }

    func testNewOutputLeasePreemptsExistingOutputLease() async throws {
        let timeline = EventTimeline()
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

        final class LeaseBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: VoiceAudioArbitrator.OutputLease?
            func set(_ lease: VoiceAudioArbitrator.OutputLease) { lock.withLock { value = lease } }
            func get() -> VoiceAudioArbitrator.OutputLease? { lock.withLock { value } }
        }
        let firstLeaseBox = LeaseBox()

        let firstLease = try await arbitrator.acquireOutputLease(
            label: "firstSpeech",
            onPreempt: {
                timeline.record("first.preempted")
                if let lease = firstLeaseBox.get() {
                    await arbitrator.releaseOutputLease(lease)
                }
            }
        )
        firstLeaseBox.set(firstLease)

        let secondLease = try await arbitrator.acquireOutputLease(
            label: "secondSpeech",
            onPreempt: {}
        )
        timeline.record("second.granted")

        let currentLabel = await arbitrator.currentOutputLeaseLabel
        XCTAssertEqual(currentLabel, "secondSpeech")
        XCTAssertEqual(timeline.events, ["first.preempted", "second.granted"])

        await arbitrator.releaseOutputLease(secondLease)
    }

    func testOutputRouteChangeForwardsToActiveOutputLease() async throws {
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

        final class RouteRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [AudioDeviceRoute] = []
            func append(_ route: AudioDeviceRoute) { lock.withLock { items.append(route) } }
            var values: [AudioDeviceRoute] { lock.withLock { items } }
        }
        let routes = RouteRecorder()

        let lease = try await arbitrator.acquireOutputLease(
            label: "avSpeechOutputService",
            onPreempt: {},
            onOutputRouteChange: { route in
                routes.append(route)
            }
        )

        let bluetoothRoute = AudioDeviceRoute(
            deviceID: 77,
            transportType: kAudioDeviceTransportTypeBluetooth
        )
        inspector.emitRouteChange(bluetoothRoute)

        let deadline = Date().addingTimeInterval(2)
        while routes.values.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(routes.values, [bluetoothRoute])
        await arbitrator.releaseOutputLease(lease)

        let trace = try XCTUnwrap(recorder.read())
        XCTAssertTrue(trace.contains("audio.outputRouteChanged"))
        XCTAssertTrue(trace.contains("outputLease=avSpeechOutputService"))
    }

    func testAVSpeechOutputServicePreemptsForDictationAndRecoversOnRouteChange() async throws {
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
        let fakeSynth = FakeSpeechOutputSynthesizer()
        let service = AVSpeechOutputService(
            synthesizer: fakeSynth,
            audioArbitrator: arbitrator
        )

        XCTAssertTrue(service.speak("Preview voice sample", configuration: .defaults))

        let acquireDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.isEmpty && Date() < acquireDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(fakeSynth.spokenTexts, ["Preview voice sample"])
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActive)

        // Output route change to Bluetooth restarts the short preview on the new device.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 88, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        let restartDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.count < 2 && Date() < restartDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(fakeSynth.spokenTexts, ["Preview voice sample", "Preview voice sample"])
        XCTAssertTrue(service.isSpeaking)

        // Dictation capture lease preempts the active preview immediately.
        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        XCTAssertFalse(service.isSpeaking)
        let outputLeaseAfterPreempt = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputLeaseAfterPreempt)
        await arbitrator.releaseCaptureLease(captureLease)

        // Starting again and losing all output devices stops cleanly and releases the lease.
        XCTAssertTrue(service.speak("Second preview", configuration: .defaults))
        let secondDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.count < 3 && Date() < secondDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))
        let stopDeadline = Date().addingTimeInterval(2)
        while service.isSpeaking && Date() < stopDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(service.isSpeaking)
        let outputLeaseAfterNoDevice = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(outputLeaseAfterNoDevice)

        // Rapid stop-then-speak guarded by monotonic playback token must not leak a lease.
        XCTAssertTrue(service.speak("Transient preview", configuration: .defaults))
        service.stop()
        XCTAssertTrue(service.speak("Final preview", configuration: .defaults))
        let finalDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.last != "Final preview" && Date() < finalDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        fakeSynth.simulateFinishLatest()
        let releaseDeadline = Date().addingTimeInterval(2)
        while await arbitrator.isOutputLeaseActive && Date() < releaseDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let leaseAfterFinish = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseAfterFinish)
    }
}
