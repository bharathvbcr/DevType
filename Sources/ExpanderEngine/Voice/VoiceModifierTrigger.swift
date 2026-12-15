import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Single hardware modifier keys that can trigger push-to-talk or hybrid hands-free dictation
/// via `EventTapEngine` without requiring a Carbon modifier chord.
public enum VoiceModifierKey: String, Codable, CaseIterable, Equatable, Sendable {
    case fn
    case rightOption
    case leftOption
    case rightCommand
    case control
    case rightControl

    /// macOS virtual hardware key code (`Carbon.HIToolbox`).
    public var keyCode: Int {
        switch self {
        case .fn: return kVK_Function
        case .rightOption: return kVK_RightOption
        case .leftOption: return kVK_Option
        case .rightCommand: return kVK_RightCommand
        case .control: return kVK_Control
        case .rightControl: return kVK_RightControl
        }
    }

    /// Corresponding `CGEventFlags` bit set while this modifier is pressed.
    public var cgEventFlag: CGEventFlags {
        switch self {
        case .fn: return .maskSecondaryFn
        case .rightOption, .leftOption: return .maskAlternate
        case .rightCommand: return .maskCommand
        case .control, .rightControl: return .maskControl
        }
    }

    /// Human-readable label shown in Voice Preferences, Home, and Shortcut Reference.
    public var displayName: String {
        switch self {
        case .fn: return "Fn"
        case .rightOption: return "Right ⌥"
        case .leftOption: return "Left ⌥"
        case .rightCommand: return "Right ⌘"
        case .control: return "Control ⌃"
        case .rightControl: return "Right ⌃"
        }
    }

    /// Matches a hardware key code from `flagsChanged` to a supported single-modifier voice trigger.
    public init?(keyCode: Int) {
        switch keyCode {
        case kVK_Function: self = .fn
        case kVK_RightOption: self = .rightOption
        case kVK_Option: self = .leftOption
        case kVK_RightCommand: self = .rightCommand
        case kVK_Control: self = .control
        case kVK_RightControl: self = .rightControl
        default: return nil
        }
    }
}

/// Pure, deterministic state machine for single-modifier voice dictation triggers.
///
/// Runs behind `EventTapEngine.voiceTriggerLock` on the tap thread (and hold timer queue).
/// Distinguishes left and right modifier hardware key codes, aborts arming whenever another
/// key or modifier is pressed (so normal chords like Right Option+Tab or Fn+F2 pass through
/// untouched), and supports Hold to Talk, Toggle, and Hybrid hands-free lock.
public struct VoiceModifierTriggerStateMachine: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var boundModifier: VoiceModifierKey?
        public var activationMode: VoicePreferences.ActivationMode
        public var shortcutsDisabled: Bool
        /// Hold duration before a press transitions from arming into active `.hold` capture.
        /// Quick taps below this threshold lock hands-free in `.hybrid` mode.
        public var holdThresholdSeconds: TimeInterval

        public init(
            boundModifier: VoiceModifierKey? = nil,
            activationMode: VoicePreferences.ActivationMode = .hybrid,
            shortcutsDisabled: Bool = false,
            holdThresholdSeconds: TimeInterval = 0.25
        ) {
            self.boundModifier = boundModifier
            self.activationMode = activationMode
            self.shortcutsDisabled = shortcutsDisabled
            self.holdThresholdSeconds = holdThresholdSeconds
        }
    }

    public enum State: Equatable, Sendable {
        case idle
        case arming(token: UInt64)
        case holding
        case handsFreeLockedWhileHeld
        case handsFree
        case handsFreeStopping(token: UInt64)
        case abortedWhileHeld
    }

    public enum Action: Equatable, Sendable {
        case none
        case armHoldTimer(token: UInt64, delay: TimeInterval)
        case cancelHoldTimer
        case startHold
        case stopHold
        case startHandsFree
        case stopHandsFree
    }

    public private(set) var configuration: Configuration
    public private(set) var state: State = .idle
    private var nextToken: UInt64 = 0

    private static let allTrackedModifierFlags: CGEventFlags = [
        .maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn
    ]

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    @discardableResult
    public mutating func updateConfiguration(_ newConfiguration: Configuration) -> Action {
        let modifierChanged = configuration.boundModifier != newConfiguration.boundModifier
        let disabledChanged = configuration.shortcutsDisabled != newConfiguration.shortcutsDisabled
        configuration = newConfiguration
        if newConfiguration.shortcutsDisabled || newConfiguration.boundModifier == nil || modifierChanged || disabledChanged {
            let hadTimer: Bool
            if case .arming = state { hadTimer = true } else { hadTimer = false }
            state = .idle
            return hadTimer ? .cancelHoldTimer : .none
        }
        return .none
    }

    /// Processes a `flagsChanged` event. Returns the side-effect action the engine must perform.
    public mutating func handleFlagsChanged(keyCode: Int64, flags: CGEventFlags) -> Action {
        guard !configuration.shortcutsDisabled,
              let bound = configuration.boundModifier else {
            return .none
        }

        let isBoundKey = Int(keyCode) == bound.keyCode
        guard isBoundKey else {
            // Another modifier key changed while the bound modifier was arming or stopping:
            // treat as a chord and abort.
            return handleOtherKeyDown()
        }

        let isPressed = flags.contains(bound.cgEventFlag)
        let otherModifiers = Self.allTrackedModifierFlags.subtracting(bound.cgEventFlag)
        let hasOtherModifiers = !flags.intersection(otherModifiers).isEmpty

        if isPressed {
            if hasOtherModifiers {
                return abortArmingToHeld()
            }
            switch state {
            case .idle:
                nextToken &+= 1
                if nextToken == 0 { nextToken = 1 }
                state = .arming(token: nextToken)
                switch configuration.activationMode {
                case .holdToTalk, .hybrid:
                    return .armHoldTimer(token: nextToken, delay: configuration.holdThresholdSeconds)
                case .toggle:
                    return .none
                }
            case .handsFree:
                nextToken &+= 1
                if nextToken == 0 { nextToken = 1 }
                state = .handsFreeStopping(token: nextToken)
                return .none
            case .arming, .holding, .handsFreeLockedWhileHeld, .handsFreeStopping, .abortedWhileHeld:
                // Ignore duplicate press events while the key is already down.
                return .none
            }
        } else {
            // Bound modifier released.
            switch state {
            case .idle:
                return .none
            case .arming:
                switch configuration.activationMode {
                case .hybrid, .toggle:
                    state = .handsFree
                    return .startHandsFree
                case .holdToTalk:
                    state = .idle
                    return .cancelHoldTimer
                }
            case .holding:
                state = .idle
                return .stopHold
            case .handsFreeLockedWhileHeld:
                state = .handsFree
                return .none
            case .handsFreeStopping:
                state = .idle
                return .stopHandsFree
            case .handsFree:
                return .none
            case .abortedWhileHeld:
                state = .idle
                return .none
            }
        }
    }

    /// Called when any non-bound keyDown (or another modifier change) arrives.
    /// Aborts pending arming so normal chords like Right Option+Tab or Fn+F2 pass through cleanly.
    public mutating func handleOtherKeyDown() -> Action {
        switch state {
        case .arming:
            state = .abortedWhileHeld
            return .cancelHoldTimer
        case .handsFreeStopping:
            state = .handsFree
            return .none
        case .idle, .holding, .handsFreeLockedWhileHeld, .handsFree, .abortedWhileHeld:
            return .none
        }
    }

    /// Called when the hold threshold timer fires for a given arming token.
    public mutating func handleHoldTimerFired(token: UInt64) -> Action {
        guard !configuration.shortcutsDisabled,
              configuration.boundModifier != nil,
              configuration.activationMode != .toggle,
              case .arming(let activeToken) = state,
              activeToken == token else {
            return .none
        }
        state = .holding
        return .startHold
    }

    /// Called when an active hold session is locked into hands-free mode (via the HUD Lock button
    /// while held, or after releasing a held trigger during modal preflight and confirming).
    public mutating func notifySessionLockedHandsFree() {
        switch state {
        case .holding:
            state = .handsFreeLockedWhileHeld
        case .idle:
            state = .handsFree
        case .arming, .handsFreeLockedWhileHeld, .handsFree, .handsFreeStopping, .abortedWhileHeld:
            break
        }
    }

    /// Called when a voice session ends externally (Escape cancel, HUD cancel, completion, or error).
    @discardableResult
    public mutating func notifySessionEnded() -> Action {
        switch state {
        case .arming:
            state = .abortedWhileHeld
            return .cancelHoldTimer
        case .holding, .handsFreeLockedWhileHeld, .handsFreeStopping:
            // Key is still physically held; ignore its eventual release.
            state = .abortedWhileHeld
            return .none
        case .handsFree:
            state = .idle
            return .none
        case .idle, .abortedWhileHeld:
            return .none
        }
    }

    private mutating func abortArmingToHeld() -> Action {
        switch state {
        case .arming:
            state = .abortedWhileHeld
            return .cancelHoldTimer
        case .handsFreeStopping:
            state = .handsFree
            return .none
        case .idle:
            state = .abortedWhileHeld
            return .none
        case .holding, .handsFreeLockedWhileHeld, .handsFree, .abortedWhileHeld:
            return .none
        }
    }
}
