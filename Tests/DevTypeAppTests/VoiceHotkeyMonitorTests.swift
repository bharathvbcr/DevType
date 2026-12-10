import AppKit
import Carbon.HIToolbox
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class VoiceHotkeyMonitorTests: XCTestCase {

    func testHoldModeStartsAfterDebounceAndStopsOnRelease() {
        var machine = VoiceModifierTriggerStateMachine(preset: .rightOption, activationMode: .hold)
        let rightOptionFlags = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.option.rawValue
                | VoiceModifierTriggerStateMachine.rightOptionDeviceMask
        )

        let downAction = machine.handleFlagsChanged(
            keyCode: UInt16(kVK_RightOption),
            modifierFlags: rightOptionFlags
        )
        guard case .scheduleHoldDebounce(let token) = downAction else {
            return XCTFail("Expected hold debounce scheduling, got \(downAction)")
        }

        XCTAssertEqual(machine.handleDebounceFired(token: token), .startHold)
        XCTAssertEqual(machine.phase, .holding)

        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_RightOption), modifierFlags: []),
            .stopHold
        )
        XCTAssertEqual(machine.phase, .idle)
    }

    func testHoldModeCancelsWhenReleasedBeforeDebounce() {
        var machine = VoiceModifierTriggerStateMachine(preset: .fn, activationMode: .hold)

        guard case .scheduleHoldDebounce(let token) = machine.handleFlagsChanged(
            keyCode: UInt16(kVK_Function),
            modifierFlags: .function
        ) else {
            return XCTFail("Expected debounce scheduling for Fn")
        }

        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_Function), modifierFlags: []),
            .cancelHoldDebounce
        )
        XCTAssertEqual(machine.handleDebounceFired(token: token), .none)
        XCTAssertEqual(machine.phase, .idle)
    }

    func testHoldModeIgnoresChordWithNonModifierKeyDuringDebounce() {
        var machine = VoiceModifierTriggerStateMachine(preset: .rightCommand, activationMode: .hold)
        let rightCmdFlags = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.command.rawValue
                | VoiceModifierTriggerStateMachine.rightCommandDeviceMask
        )

        guard case .scheduleHoldDebounce(let token) = machine.handleFlagsChanged(
            keyCode: UInt16(kVK_RightCommand),
            modifierFlags: rightCmdFlags
        ) else {
            return XCTFail("Expected debounce scheduling for Right Command")
        }

        // Pressing a non-modifier key (e.g. Cmd+C) cancels the pending dictation trigger.
        XCTAssertEqual(machine.handleKeyDown(), .cancelHoldDebounce)
        XCTAssertEqual(machine.phase, .suppressedUntilRelease)
        XCTAssertEqual(machine.handleDebounceFired(token: token), .none)

        // Releasing Right Command resets to idle without firing stopHold.
        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_RightCommand), modifierFlags: []),
            .none
        )
        XCTAssertEqual(machine.phase, .idle)
    }

    func testHoldModeIgnoresChordWithAnotherModifierDuringDebounce() {
        var machine = VoiceModifierTriggerStateMachine(preset: .leftOption, activationMode: .hold)
        let leftOptionFlags = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.option.rawValue
                | VoiceModifierTriggerStateMachine.leftOptionDeviceMask
        )

        guard case .scheduleHoldDebounce = machine.handleFlagsChanged(
            keyCode: UInt16(kVK_Option),
            modifierFlags: leftOptionFlags
        ) else {
            return XCTFail("Expected debounce scheduling for Left Option")
        }

        let chordFlags = NSEvent.ModifierFlags(
            rawValue: leftOptionFlags.rawValue | NSEvent.ModifierFlags.command.rawValue
        )
        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_Command), modifierFlags: chordFlags),
            .cancelHoldDebounce
        )
        XCTAssertEqual(machine.phase, .suppressedUntilRelease)
    }

    func testWrongSideOptionKeyIsIgnored() {
        var machine = VoiceModifierTriggerStateMachine(preset: .rightOption, activationMode: .hold)
        let leftOptionFlags = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.option.rawValue
                | VoiceModifierTriggerStateMachine.leftOptionDeviceMask
        )

        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_Option), modifierFlags: leftOptionFlags),
            .none
        )
        XCTAssertEqual(machine.phase, .idle)
    }

    func testToggleModeFiresOnCleanReleaseAndIgnoresChords() {
        var machine = VoiceModifierTriggerStateMachine(preset: .rightOption, activationMode: .toggle)

        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_RightOption), modifierFlags: .option),
            .none
        )
        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_RightOption), modifierFlags: []),
            .toggle
        )

        // With an intervening non-modifier key, releasing Right Option does not toggle.
        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_RightOption), modifierFlags: .option),
            .none
        )
        XCTAssertEqual(machine.handleKeyDown(), .none)
        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_RightOption), modifierFlags: []),
            .none
        )
        XCTAssertEqual(machine.phase, .idle)
    }

    func testSuppressActiveHoldPreventsSpuriousStopAfterEscapeCancel() {
        var machine = VoiceModifierTriggerStateMachine(preset: .rightOption, activationMode: .hold)

        guard case .scheduleHoldDebounce(let token) = machine.handleFlagsChanged(
            keyCode: UInt16(kVK_RightOption),
            modifierFlags: .option
        ) else {
            return XCTFail("Expected debounce scheduling")
        }
        XCTAssertEqual(machine.handleDebounceFired(token: token), .startHold)

        XCTAssertEqual(machine.suppressActiveHoldUntilRelease(), .none)
        XCTAssertEqual(machine.phase, .suppressedUntilRelease)

        XCTAssertEqual(
            machine.handleFlagsChanged(keyCode: UInt16(kVK_RightOption), modifierFlags: []),
            .none
        )
        XCTAssertEqual(machine.phase, .idle)
    }

    func testMonitorTearsDownForCustomChordAndDisabledShortcuts() {
        let monitor = VoiceHotkeyMonitor()
        defer { monitor.shutdown() }

        monitor.configure(preset: .customChord, activationMode: .hold, shortcutsDisabled: false)
        XCTAssertFalse(monitor.isModifierMonitoringActive)

        monitor.configure(preset: .rightOption, activationMode: .hold, shortcutsDisabled: true)
        XCTAssertFalse(monitor.isModifierMonitoringActive)

        monitor.configure(preset: .rightOption, activationMode: .hold, shortcutsDisabled: false)
        XCTAssertTrue(monitor.isModifierMonitoringActive)

        monitor.configure(preset: .customChord, activationMode: .hold, shortcutsDisabled: false)
        XCTAssertFalse(monitor.isModifierMonitoringActive)
    }

    func testEscapeMonitorInstallsOnlyWhileSessionIsActive() {
        let monitor = VoiceHotkeyMonitor()
        defer { monitor.shutdown() }

        XCTAssertFalse(monitor.isEscapeMonitoringActive)

        monitor.setSessionActive(true)
        XCTAssertTrue(monitor.isEscapeMonitoringActive)

        monitor.setSessionActive(false)
        XCTAssertFalse(monitor.isEscapeMonitoringActive)
    }
}
