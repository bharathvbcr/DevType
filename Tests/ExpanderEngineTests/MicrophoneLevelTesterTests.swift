import AVFoundation
import XCTest
@testable import ExpanderEngine

/// Runs against a fake input and an isolated arbitrator: no test here opens a microphone.
final class MicrophoneLevelTesterTests: XCTestCase {
    private final class Levels: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Float] = []
        func append(_ level: Float) { lock.withLock { storage.append(level) } }
        var values: [Float] { lock.withLock { storage } }
    }

    private func makeTester(
        arbitrator: VoiceAudioArbitrator,
        input: FakeCaptureInput?,
        permitted: Bool = true,
        hasDevice: Bool = true,
        duration: Duration = .seconds(30)
    ) -> MicrophoneLevelTester {
        MicrophoneLevelTester(
            arbitrator: arbitrator,
            hasPermission: { permitted },
            hasInputDevice: { hasDevice },
            openInput: {
                guard let input else {
                    throw VoiceFailure(stage: .audioCapture, code: .noMicrophone, redactedDetail: "fake")
                }
                return input
            },
            duration: duration,
            pollInterval: .milliseconds(5)
        )
    }

    private func waitUntilStarted(_ input: FakeCaptureInput) async throws {
        for _ in 0..<1_000 where !input.wasStarted {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(input.wasStarted)
    }

    func testReportsSoundAndReturnsTheChannel() async throws {
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let input = try FakeCaptureInput()
        let tester = makeTester(arbitrator: arbitrator, input: input)
        let levels = Levels()

        let test = Task { await tester.run { levels.append($0) } }
        try await waitUntilStarted(input)
        let isHeld = await arbitrator.isCaptureLeaseActive
        XCTAssertTrue(isHeld, "The test must own the channel while it listens")
        try input.deliver(chunks: 2)
        for _ in 0..<1_000 where levels.values.isEmpty {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        test.cancel()

        let outcome = await test.value
        XCTAssertEqual(outcome, .heard)
        XCTAssertEqual(try XCTUnwrap(levels.values.max()), 0.5, accuracy: 0.01)
        XCTAssertGreaterThan(input.stopCount, 0)
        let isStillHeld = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(isStillHeld)
    }

    func testNoSoundForTheWholeTestIsSilent() async throws {
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let input = try FakeCaptureInput()
        let tester = makeTester(arbitrator: arbitrator, input: input, duration: .milliseconds(40))
        let outcome = await tester.run { _ in }
        XCTAssertEqual(outcome, .silent)
        XCTAssertGreaterThan(input.stopCount, 0)
    }

    func testStoppingEarlyGivesNoVerdict() async throws {
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let input = try FakeCaptureInput()
        let tester = makeTester(arbitrator: arbitrator, input: input)
        let test = Task { await tester.run { _ in } }
        try await waitUntilStarted(input)
        test.cancel()
        let outcome = await test.value
        XCTAssertEqual(outcome, .stopped)
        let isHeld = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(isHeld)
    }

    /// A cancelled run keeps the microphone until its poll sleep unwinds. Reporting that as `.busy`
    /// would blame a dictation that is not running.
    func testRestartingWaitsForTheStoppedRunButNotForALiveOne() async throws {
        let input = try FakeCaptureInput()
        let tester = makeTester(
            arbitrator: .makeTestingInstance(),
            input: input,
            duration: .seconds(1)
        )
        let first = Task { await tester.run { _ in } }
        try await waitUntilStarted(input)
        let whileLive = await tester.run { _ in }
        XCTAssertEqual(whileLive, .busy)

        first.cancel()
        let restarted = await tester.run { _ in }
        XCTAssertEqual(restarted, .silent)
        let stopped = await first.value
        XCTAssertEqual(stopped, .stopped)
    }

    func testLosingTheInputDuringTheTestFails() async throws {
        let input = try FakeCaptureInput()
        let tester = makeTester(arbitrator: .makeTestingInstance(), input: input)
        let test = Task { await tester.run { _ in } }
        try await waitUntilStarted(input)
        input.simulateDeviceChange()
        let outcome = await test.value
        XCTAssertEqual(outcome, .failed)
    }

    func testRefusesWithoutPermissionOrDevice() async throws {
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let input = try FakeCaptureInput()
        let notPermitted = await makeTester(arbitrator: arbitrator, input: input, permitted: false).run { _ in }
        XCTAssertEqual(notPermitted, .notPermitted)
        let noDevice = await makeTester(arbitrator: arbitrator, input: input, hasDevice: false).run { _ in }
        XCTAssertEqual(noDevice, .noDevice)
        XCTAssertFalse(input.wasStarted)

        let unopened = await makeTester(arbitrator: arbitrator, input: nil).run { _ in }
        XCTAssertEqual(unopened, .noDevice)
        let isHeld = await arbitrator.isCaptureLeaseActive
        XCTAssertFalse(isHeld)
    }

    /// Queueing behind a dictation would open the microphone after the user moved on, and asking
    /// during Read Aloud would cut the speech off.
    func testRefusesWhileDictationOrSpeechOwnsTheChannel() async throws {
        let input = try FakeCaptureInput()
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let tester = makeTester(arbitrator: arbitrator, input: input)

        let capture = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        let duringDictation = await tester.run { _ in }
        XCTAssertEqual(duringDictation, .busy)
        let isCaptureHeld = await arbitrator.isCaptureLeaseActive
        XCTAssertTrue(isCaptureHeld, "A refused test must not release someone else's lease")
        await arbitrator.releaseCaptureLease(capture)

        let output = try await arbitrator.acquireOutputLease(for: SessionGeneration(rawValue: 2))
        let duringSpeech = await tester.run { _ in }
        XCTAssertEqual(duringSpeech, .busy)
        let isOutputHeld = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(isOutputHeld)
        await arbitrator.releaseOutputLease(output)
        XCTAssertFalse(input.wasStarted)
    }

    func testMeterFractionIsBoundedAndMonotonic() {
        XCTAssertEqual(MicrophoneLevelTester.meterFraction(forLevel: 0), 0)
        XCTAssertEqual(MicrophoneLevelTester.meterFraction(forLevel: .nan), 0)
        XCTAssertEqual(MicrophoneLevelTester.meterFraction(forLevel: 0.0_001), 0)
        XCTAssertEqual(MicrophoneLevelTester.meterFraction(forLevel: 1), 1, accuracy: 0.0_001)
        XCTAssertEqual(MicrophoneLevelTester.meterFraction(forLevel: 4), 1)
        XCTAssertEqual(MicrophoneLevelTester.meterFraction(forLevel: 0.1), 2.0 / 3.0, accuracy: 0.0_001)
    }
}
