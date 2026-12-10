import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine

final class VoiceModifierTriggerStateMachineTests: XCTestCase {

    func testHoldToTalkStartsOnHoldTimerAndStopsOnRelease() {
        var machine = VoiceModifierTriggerStateMachine(
            configuration: .init(boundModifier: .rightOption, activationMode: .holdToTalk)
        )

        let down = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.rightOption.keyCode),
            flags: .maskAlternate
        )
        guard case .armHoldTimer(let token, _) = down else {
            return XCTFail("Expected hold timer to be scheduled, got \(down)")
        }

        let hold = machine.handleHoldTimerFired(token: token)
        XCTAssertEqual(hold, .startHold)

        let release = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.rightOption.keyCode),
            flags: []
        )
        XCTAssertEqual(release, .stopHold)
    }

    func testLeftOptionDoesNotTriggerRightOption() {
        var machine = VoiceModifierTriggerStateMachine(
            configuration: .init(boundModifier: .rightOption, activationMode: .holdToTalk)
        )

        let down = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.leftOption.keyCode),
            flags: .maskAlternate
        )
        XCTAssertEqual(down, .none)
    }

    func testOtherKeyDownAbortsArmedModifier() {
        var machine = VoiceModifierTriggerStateMachine(
            configuration: .init(boundModifier: .rightOption, activationMode: .hybrid)
        )

        let down = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.rightOption.keyCode),
            flags: .maskAlternate
        )
        guard case .armHoldTimer(let token, _) = down else {
            return XCTFail("Expected hold timer")
        }

        XCTAssertEqual(machine.handleOtherKeyDown(), .cancelHoldTimer)
        // Stale timer after abort must be ignored.
        XCTAssertEqual(machine.handleHoldTimerFired(token: token), .none)
        // Releasing the modifier after using it in a chord (e.g. Option+E) must not trigger hands-free.
        let up = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.rightOption.keyCode),
            flags: []
        )
        XCTAssertEqual(up, .none)
    }

    func testHybridQuickTapStartsAndStopsHandsFree() {
        var machine = VoiceModifierTriggerStateMachine(
            configuration: .init(boundModifier: .fn, activationMode: .hybrid)
        )

        let down1 = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.fn.keyCode),
            flags: .maskSecondaryFn
        )
        guard case .armHoldTimer = down1 else {
            return XCTFail("Expected hold timer in hybrid mode")
        }

        // Release before hold timer fires -> starts hands-free.
        let up1 = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.fn.keyCode),
            flags: []
        )
        XCTAssertEqual(up1, .startHandsFree)

        // Tap again while in hands-free -> stops hands-free on release.
        let down2 = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.fn.keyCode),
            flags: .maskSecondaryFn
        )
        XCTAssertEqual(down2, .none)
        let up2 = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.fn.keyCode),
            flags: []
        )
        XCTAssertEqual(up2, .stopHandsFree)
    }

    func testLockInHandsFreeIgnoresSubsequentKeyRelease() {
        var machine = VoiceModifierTriggerStateMachine(
            configuration: .init(boundModifier: .rightCommand, activationMode: .hybrid)
        )

        guard case .armHoldTimer(let token, _) = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.rightCommand.keyCode),
            flags: .maskCommand
        ) else {
            return XCTFail("Expected hold timer")
        }
        XCTAssertEqual(machine.handleHoldTimerFired(token: token), .startHold)

        machine.notifySessionLockedHandsFree()

        // Releasing the modifier after locking into hands-free must NOT stop recording.
        let release = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.rightCommand.keyCode),
            flags: []
        )
        XCTAssertEqual(release, .none)

        // Tapping again stops the hands-free session.
        XCTAssertEqual(
            machine.handleFlagsChanged(
                keyCode: Int64(VoiceModifierKey.rightCommand.keyCode),
                flags: .maskCommand
            ),
            .none
        )
        XCTAssertEqual(
            machine.handleFlagsChanged(
                keyCode: Int64(VoiceModifierKey.rightCommand.keyCode),
                flags: []
            ),
            .stopHandsFree
        )
    }

    func testShortcutsDisabledSuppressesTrigger() {
        var machine = VoiceModifierTriggerStateMachine(
            configuration: .init(
                boundModifier: .fn,
                activationMode: .hybrid,
                shortcutsDisabled: true
            )
        )

        let down = machine.handleFlagsChanged(
            keyCode: Int64(VoiceModifierKey.fn.keyCode),
            flags: .maskSecondaryFn
        )
        XCTAssertEqual(down, .none)
    }
}

final class EventTapVoiceInterceptionTests: TapEventTestCase {

    func testEscapeIsNotSwallowedWhenVoiceSessionIsIdle() {
        engine.setVoiceSessionActive(false)
        var cancelled = false
        engine.onVoiceEscapeCancel = { cancelled = true }

        let result = key("", keyCode: Int64(kVK_Escape))
        XCTAssertNotNil(result, "Escape must pass through when no voice session is active")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(cancelled)
    }

    func testEscapeIsSwallowedAndCancelsWhenVoiceSessionIsActive() {
        engine.liveSecureInputProbe = { false }
        engine.setVoiceSessionActive(true)
        let exp = expectation(description: "onVoiceEscapeCancel called")
        engine.onVoiceEscapeCancel = { exp.fulfill() }

        let result = key("", keyCode: Int64(kVK_Escape))
        XCTAssertNil(result, "Bare Escape must be swallowed while a voice session is active")
        wait(for: [exp], timeout: 1.0)
    }

    func testEscapeIsNotSwallowedDuringSecureInput() {
        engine.liveSecureInputProbe = { true }
        engine.setVoiceSessionActive(true)
        var cancelled = false
        engine.onVoiceEscapeCancel = { cancelled = true }

        let result = key("", keyCode: Int64(kVK_Escape))
        XCTAssertNotNil(result, "Escape must never be swallowed during Secure Input")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(cancelled)
    }

    func testModifiedEscapePassesThroughEvenWhenVoiceSessionIsActive() {
        engine.liveSecureInputProbe = { false }
        engine.setVoiceSessionActive(true)
        var cancelled = false
        engine.onVoiceEscapeCancel = { cancelled = true }

        let result = key("", keyCode: Int64(kVK_Escape), flags: .maskCommand)
        XCTAssertNotNil(result, "Cmd+Escape must pass through to macOS")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(cancelled)
    }
}
