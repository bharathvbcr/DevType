import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class VoiceHUDRecoveryTests: XCTestCase {
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func button(in hud: VoiceHUDPanel, action selectorName: String) throws -> NSButton {
        let root = try XCTUnwrap(hud.contentView)
        return try XCTUnwrap(
            descendants(of: root)
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString(selectorName) }
        )
    }

    func testRecoverableErrorEnablesBothHeaderAndInlineCopyWithFullSavedTranscript() throws {
        _ = NSApplication.shared
        var copiedTexts: [String] = []
        let hud = VoiceHUDPanel(clipboardWriter: { text in
            copiedTexts.append(text)
            return true
        })
        defer {
            ToastPanel.dismiss()
            hud.hide()
        }

        let savedTranscript = "Saved full dictation transcript with Unicode 🧪\nand a second line."
        let sessionID = VoiceSessionID()

        // Never call updateTranscript(_:) — canonicalTranscript must be populated from .recoverableError.
        hud.updateState(.recoverableError(
            message: "Target app changed. Dictation was saved.",
            transcript: savedTranscript,
            sessionID: sessionID
        ))

        let headerCopy = try button(in: hud, action: "copyTranscript")
        let inlineCopy = try button(in: hud, action: "copyRecoveryTranscript")

        XCTAssertTrue(headerCopy.isEnabled)
        XCTAssertFalse(inlineCopy.isHidden)
        XCTAssertTrue(inlineCopy.isEnabled)

        headerCopy.performClick(nil)
        inlineCopy.performClick(nil)

        XCTAssertEqual(copiedTexts, [savedTranscript, savedTranscript])
    }

    func testRecoverableErrorReviewActionInvokesHandlerWithSessionIDAndHidesHUD() throws {
        _ = NSApplication.shared
        var reviewedSessionID: VoiceSessionID?
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            reviewHandler: { sessionID in
                reviewedSessionID = sessionID
            }
        )
        defer { hud.hide() }

        let expectedID = VoiceSessionID()
        hud.updateState(.recoverableError(
            message: "Insertion failed. Dictation was saved.",
            transcript: "Saved transcript text",
            sessionID: expectedID
        ))

        let reviewBtn = try button(in: hud, action: "reviewRecoveredTranscript")
        XCTAssertFalse(reviewBtn.isHidden)
        XCTAssertTrue(reviewBtn.isEnabled)

        reviewBtn.performClick(nil)

        XCTAssertEqual(reviewedSessionID, expectedID)
        XCTAssertFalse(hud.isVisible, "Reviewing a recovered transcript should dismiss the floating HUD")
    }

    func testRecoverableErrorHidesReviewButtonWhenSessionIDIsNil() throws {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            reviewHandler: { _ in
                XCTFail("Review handler must not fire when sessionID is nil")
            }
        )
        defer { hud.hide() }

        hud.updateState(.recoverableError(
            message: "Dictation was saved.",
            transcript: "Saved text without session reference",
            sessionID: nil
        ))

        let inlineCopy = try button(in: hud, action: "copyRecoveryTranscript")
        let reviewBtn = try button(in: hud, action: "reviewRecoveredTranscript")

        XCTAssertFalse(inlineCopy.isHidden)
        XCTAssertTrue(inlineCopy.isEnabled)
        XCTAssertTrue(reviewBtn.isHidden)
        XCTAssertFalse(reviewBtn.isEnabled)
    }

    func testRecoveryBarAppearsOnlyInRecoverableErrorAndHidesInOtherStatesAndCompactMode() throws {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer {
            hud.updateState(.success(text: ""))
            hud.hide()
        }

        let inlineCopy = try button(in: hud, action: "copyRecoveryTranscript")
        let compactBtn = try button(in: hud, action: "toggleCompact")

        hud.updateState(.listening(modelName: "Apple Speech"))
        XCTAssertTrue(inlineCopy.isHiddenOrHasHiddenAncestor)

        hud.updateState(.error(message: "Microphone unavailable"))
        XCTAssertTrue(inlineCopy.isHiddenOrHasHiddenAncestor)

        hud.updateState(.recoverableError(
            message: "Could not insert into target app.",
            transcript: "Saved dictation text",
            sessionID: VoiceSessionID()
        ))
        XCTAssertFalse(inlineCopy.isHiddenOrHasHiddenAncestor)

        // Compact mode collapses the recovery bar; expanding restores it.
        compactBtn.performClick(nil)
        XCTAssertTrue(inlineCopy.isHiddenOrHasHiddenAncestor)

        compactBtn.performClick(nil)
        XCTAssertFalse(inlineCopy.isHiddenOrHasHiddenAncestor)

        // Transitioning to a non-recovery terminal state hides the recovery bar.
        hud.updateState(.success(text: "Done"))
        XCTAssertTrue(inlineCopy.isHiddenOrHasHiddenAncestor)
    }

    func testRecoverableErrorHoldsForRecoveryHoldDurationAndPausesWhenPinned() throws {
        _ = NSApplication.shared
        VoiceHUDPresentationTiming.errorHoldDuration = 0.05
        VoiceHUDPresentationTiming.recoveryHoldDuration = 0.25
        VoiceHUDPresentationTiming.fadeOutDuration = 0.02
        defer { VoiceHUDPresentationTiming.resetToDefaults() }

        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        hud.updateState(.recoverableError(
            message: "Saved dictation",
            transcript: "Keep this visible longer than plain errors",
            sessionID: VoiceSessionID()
        ))

        // Still visible after errorHoldDuration has elapsed.
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertTrue(hud.isVisible, "Recoverable error must hold longer than errorHoldDuration")

        // Dismisses after recoveryHoldDuration + fadeOutDuration.
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertFalse(hud.isVisible, "Recoverable error must auto-dismiss after recoveryHoldDuration")

        // Pinning pauses auto-dismiss.
        let pinBtn = try button(in: hud, action: "togglePin")
        hud.updateState(.recoverableError(
            message: "Saved dictation",
            transcript: "Pinned recovery should stay open",
            sessionID: VoiceSessionID()
        ))
        pinBtn.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        XCTAssertTrue(hud.isVisible, "Pinning must keep the recoverable error HUD open")
    }

    func testVoiceHUDPanelRemainsNonActivatingAndAccessibleInRecoverableError() throws {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        hud.updateState(.recoverableError(
            message: "Saved dictation",
            transcript: "Accessible recovery bar",
            sessionID: VoiceSessionID()
        ))

        XCTAssertFalse(hud.canBecomeKey)
        XCTAssertFalse(hud.canBecomeMain)
        let buttons = descendants(of: try XCTUnwrap(hud.contentView)).compactMap { $0 as? NSButton }
        XCTAssertTrue(buttons.allSatisfy { $0.accessibilityRole() == .button })
    }

    private final class SignalRecorder: @unchecked Sendable {
        private let lock = UnfairLock()
        private var signals: [ActivitySignal] = []

        func append(_ signal: ActivitySignal) {
            lock.withLock { signals.append(signal) }
        }

        func snapshot() -> [ActivitySignal] {
            lock.withLock { signals }
        }

        func clear() {
            lock.withLock { signals.removeAll() }
        }
    }

    func testVoiceRecoverableSessionRequestPublishesLiveSignalOnlyWhenSummaryExists() async {
        let sessionID = VoiceSessionID()
        let recordedAt = Date(timeIntervalSince1970: 1_750_001_000)
        let expectedSummary = RecoverableSessionSummary(
            sessionID: sessionID,
            recordedAt: recordedAt,
            characterCount: 18,
            transcript: "Recovered sentence"
        )

        let recorder = SignalRecorder()
        let request = VoiceRecoverableSessionRequest(attempt: 7)

        let resolved = await request.resolveAndPublish(
            summaryLookup: { generation in
                XCTAssertEqual(generation, SessionGeneration(rawValue: 7))
                return expectedSummary
            },
            publishSignal: { signal in
                recorder.append(signal)
            }
        )

        XCTAssertEqual(resolved, expectedSummary)
        XCTAssertEqual(
            recorder.snapshot(),
            [.voiceRecovery(sessionID: sessionID, characterCount: 18, recordedAt: recordedAt)]
        )

        recorder.clear()
        let missing = await request.resolveAndPublish(
            summaryLookup: { _ in nil },
            publishSignal: { signal in
                recorder.append(signal)
            }
        )

        XCTAssertNil(missing)
        XCTAssertTrue(recorder.snapshot().isEmpty)
    }
}
