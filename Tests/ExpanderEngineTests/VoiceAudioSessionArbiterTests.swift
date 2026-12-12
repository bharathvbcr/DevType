import XCTest
@testable import ExpanderEngine

private final class LockedEvents: @unchecked Sendable {
    private let lock = UnfairLock()
    private var storage: [String] = []

    var values: [String] {
        lock.withLock { storage }
    }

    func append(_ event: String) {
        lock.withLock { storage.append(event) }
    }
}

final class VoiceAudioSessionArbiterTests: XCTestCase {

    func testDictationPreemptsLiveSpeechAndAwaitsRevocationCompletionBeforeGranting() async {
        let arbiter = VoiceAudioSessionArbiter()
        let events = LockedEvents()

        let liveLease = await arbiter.acquire(.liveSpeech) {
            events.append("liveSpeech.revoke.begin")
            try? await Task.sleep(nanoseconds: 30_000_000)
            events.append("liveSpeech.revoke.end")
        }
        XCTAssertNotNil(liveLease)
        let activeBefore = await arbiter.activeKind
        XCTAssertEqual(activeBefore, .liveSpeech)

        let dictationLease = await arbiter.acquire(.dictation) {
            events.append("dictation.revoke")
        }
        events.append("dictation.granted")

        XCTAssertNotNil(dictationLease)
        let activeAfter = await arbiter.activeKind
        XCTAssertEqual(activeAfter, .dictation)
        XCTAssertEqual(
            events.values,
            ["liveSpeech.revoke.begin", "liveSpeech.revoke.end", "dictation.granted"]
        )
    }

    func testDictationPreemptsPreferencesPreviewAndAwaitsRevocationCompletion() async {
        let arbiter = VoiceAudioSessionArbiter()
        let events = LockedEvents()

        let previewLease = await arbiter.acquire(.preferencesPreview) {
            events.append("preview.revoke.begin")
            try? await Task.sleep(nanoseconds: 20_000_000)
            events.append("preview.revoke.end")
        }
        XCTAssertNotNil(previewLease)

        let dictationLease = await arbiter.acquire(.dictation) {}
        events.append("dictation.granted")

        XCTAssertNotNil(dictationLease)
        XCTAssertEqual(
            events.values,
            ["preview.revoke.begin", "preview.revoke.end", "dictation.granted"]
        )
    }

    func testPreferencesPreviewPreemptsLiveSpeechAndAwaitsRevocation() async {
        let arbiter = VoiceAudioSessionArbiter()
        let events = LockedEvents()

        let liveLease = await arbiter.acquire(.liveSpeech) {
            events.append("liveSpeech.revoke.begin")
            try? await Task.sleep(nanoseconds: 20_000_000)
            events.append("liveSpeech.revoke.end")
        }
        XCTAssertNotNil(liveLease)

        let previewLease = await arbiter.acquire(.preferencesPreview) {}
        events.append("preview.granted")

        XCTAssertNotNil(previewLease)
        let activeKind = await arbiter.activeKind
        XCTAssertEqual(activeKind, .preferencesPreview)
        XCTAssertEqual(
            events.values,
            ["liveSpeech.revoke.begin", "liveSpeech.revoke.end", "preview.granted"]
        )
    }

    func testLiveSpeechAndPreferencesPreviewAreRefusedWhileDictationHoldsLease() async {
        let arbiter = VoiceAudioSessionArbiter()
        let events = LockedEvents()

        guard let dictationLease = await arbiter.acquire(.dictation, onRevoke: {
            events.append("dictation.revoked")
        }) else {
            return XCTFail("Expected dictation lease to be granted")
        }

        let liveRefused = await arbiter.acquire(.liveSpeech) {
            events.append("live.revoked")
        }
        XCTAssertNil(liveRefused, "liveSpeech must be refused while dictation holds priority")

        let previewRefused = await arbiter.acquire(.preferencesPreview) {
            events.append("preview.revoked")
        }
        XCTAssertNil(previewRefused, "preferencesPreview must be refused while dictation holds priority")

        let stillActive = await arbiter.currentLease
        XCTAssertEqual(stillActive, dictationLease)
        XCTAssertTrue(events.values.isEmpty)

        await arbiter.release(dictationLease)
        let afterRelease = await arbiter.currentLease
        XCTAssertNil(afterRelease)

        let liveGranted = await arbiter.acquire(.liveSpeech) {}
        XCTAssertNotNil(liveGranted, "liveSpeech must be granted once dictation releases its lease")
    }

    func testStaleLeaseReleaseDoesNotClearCurrentOwner() async {
        let arbiter = VoiceAudioSessionArbiter()

        guard let first = await arbiter.acquire(.liveSpeech, onRevoke: {}) else {
            return XCTFail("Expected initial liveSpeech lease")
        }
        guard let second = await arbiter.acquire(.preferencesPreview, onRevoke: {}) else {
            return XCTFail("Expected preferencesPreview lease")
        }

        await arbiter.release(first)
        let active = await arbiter.currentLease
        XCTAssertEqual(active, second)
    }

    func testRevokeAllClearsActiveLeaseAndInvalidatesInFlightAcquisition() async {
        let arbiter = VoiceAudioSessionArbiter()
        let events = LockedEvents()

        let initial = await arbiter.acquire(.liveSpeech) {
            events.append("initial.revoke.begin")
            try? await Task.sleep(nanoseconds: 50_000_000)
            events.append("initial.revoke.end")
        }
        XCTAssertNotNil(initial)

        let pendingDictation = Task {
            await arbiter.acquire(.dictation) {
                events.append("dictation.revoke")
            }
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
        await arbiter.revokeAll()

        let grantedLease = await pendingDictation.value
        XCTAssertNil(
            grantedLease,
            "An acquisition awaiting revocation must not be granted after revokeAll() runs"
        )
        let finalLease = await arbiter.currentLease
        XCTAssertNil(finalLease)
        XCTAssertEqual(events.values, ["initial.revoke.begin", "initial.revoke.end"])
    }
}
