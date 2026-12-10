import AppKit
import Carbon.HIToolbox
import ExpanderEngine

/// Pure state machine for single-modifier voice dictation triggers.
///
/// Tracks modifier `.flagsChanged` and non-modifier `.keyDown` events to distinguish an
/// intentional single-modifier hold or tap from ordinary keyboard shortcuts (e.g. `⌥←`, `⌘C`).
struct VoiceModifierTriggerStateMachine {
    enum Phase: Equatable {
        case idle
        case pendingHoldDebounce(token: UInt64)
        case holding
        case pendingTogglePress
        case suppressedUntilRelease
    }

    enum Action: Equatable {
        case none
        case scheduleHoldDebounce(token: UInt64)
        case cancelHoldDebounce
        case startHold
        case stopHold
        case toggle
    }

    /// Relevant modifier flags that participate in shortcut chords.
    static let chordModifierMask: NSEvent.ModifierFlags = [
        .command, .option, .control, .shift, .function
    ]

    /// Device-dependent modifier bits from IOLLEvent.h (`NX_DEVICE*KEYMASK`).
    static let leftCommandDeviceMask: UInt = 0x0000_0008
    static let rightCommandDeviceMask: UInt = 0x0000_0010
    static let leftOptionDeviceMask: UInt = 0x0000_0020
    static let rightOptionDeviceMask: UInt = 0x0000_0040

    private(set) var preset: VoiceTriggerPreset
    private(set) var activationMode: VoiceActivationMode
    private(set) var phase: Phase = .idle
    private var nextDebounceToken: UInt64 = 0

    init(
        preset: VoiceTriggerPreset = .rightOption,
        activationMode: VoiceActivationMode = .hold
    ) {
        self.preset = preset
        self.activationMode = activationMode
    }

    mutating func reset(
        preset: VoiceTriggerPreset? = nil,
        activationMode: VoiceActivationMode? = nil
    ) {
        if let preset { self.preset = preset }
        if let activationMode { self.activationMode = activationMode }
        phase = .idle
    }

    /// Called when an active dictation session is cancelled (e.g. via Escape) so releasing
    /// a still-held modifier key does not trigger a spurious hold-release stop.
    mutating func suppressActiveHoldUntilRelease() -> Action {
        switch phase {
        case .pendingHoldDebounce:
            phase = .suppressedUntilRelease
            return .cancelHoldDebounce
        case .holding, .pendingTogglePress:
            phase = .suppressedUntilRelease
            return .none
        case .idle, .suppressedUntilRelease:
            return .none
        }
    }

    /// Processes a `.flagsChanged` event.
    mutating func handleFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Action {
        guard let target = Self.targetDescriptor(for: preset) else { return .none }
        let relevant = modifierFlags.intersection(Self.chordModifierMask)
        let isTargetKey = keyCode == target.keyCode
        let targetPressed = target.isPressed(in: modifierFlags)

        switch phase {
        case .idle:
            // Only start when the target modifier key itself was pressed with no other
            // chord modifiers held simultaneously.
            guard isTargetKey, targetPressed, relevant == target.flag else {
                return .none
            }
            switch activationMode {
            case .hold:
                nextDebounceToken &+= 1
                if nextDebounceToken == 0 { nextDebounceToken = 1 }
                phase = .pendingHoldDebounce(token: nextDebounceToken)
                return .scheduleHoldDebounce(token: nextDebounceToken)
            case .toggle:
                phase = .pendingTogglePress
                return .none
            }

        case .pendingHoldDebounce:
            if !targetPressed {
                // Released before the debounce window elapsed — treat as an accidental tap.
                phase = .idle
                return .cancelHoldDebounce
            }
            if !isTargetKey || relevant != target.flag {
                // Another modifier was pressed during the debounce window — this is a chord.
                phase = .suppressedUntilRelease
                return .cancelHoldDebounce
            }
            return .none

        case .holding:
            if !targetPressed {
                phase = .idle
                return .stopHold
            }
            return .none

        case .pendingTogglePress:
            if !targetPressed {
                phase = .idle
                return .toggle
            }
            if !isTargetKey || relevant != target.flag {
                // Another modifier was pressed while the target key was held — chord.
                phase = .suppressedUntilRelease
                return .none
            }
            return .none

        case .suppressedUntilRelease:
            if !targetPressed {
                phase = .idle
            }
            return .none
        }
    }

    /// Processes a non-modifier `.keyDown` event. Any key pressed while the target modifier
    /// is pending suppresses dictation so normal shortcuts never trigger it.
    mutating func handleKeyDown() -> Action {
        switch phase {
        case .pendingHoldDebounce:
            phase = .suppressedUntilRelease
            return .cancelHoldDebounce
        case .pendingTogglePress:
            phase = .suppressedUntilRelease
            return .none
        case .idle, .holding, .suppressedUntilRelease:
            return .none
        }
    }

    /// Processes expiration of the hold debounce timer.
    mutating func handleDebounceFired(token: UInt64) -> Action {
        guard phase == .pendingHoldDebounce(token: token) else { return .none }
        phase = .holding
        return .startHold
    }

    // MARK: - Modifier target mapping

    struct ModifierTarget {
        let keyCode: UInt16
        let flag: NSEvent.ModifierFlags
        let sideDeviceMask: UInt?
        let combinedSideDeviceMask: UInt?

        func isPressed(in flags: NSEvent.ModifierFlags) -> Bool {
            guard flags.contains(flag) else { return false }
            guard let sideDeviceMask, let combinedSideDeviceMask else { return true }
            let raw = flags.rawValue
            // Real macOS hardware events set the left/right device-dependent bit. When neither
            // side bit is set (e.g. synthetic test events), fall back to the generic flag.
            if (raw & combinedSideDeviceMask) != 0 {
                return (raw & sideDeviceMask) != 0
            }
            return true
        }
    }

    static func targetDescriptor(for preset: VoiceTriggerPreset) -> ModifierTarget? {
        switch preset {
        case .fn:
            return ModifierTarget(
                keyCode: UInt16(kVK_Function),
                flag: .function,
                sideDeviceMask: nil,
                combinedSideDeviceMask: nil
            )
        case .rightOption:
            return ModifierTarget(
                keyCode: UInt16(kVK_RightOption),
                flag: .option,
                sideDeviceMask: rightOptionDeviceMask,
                combinedSideDeviceMask: leftOptionDeviceMask | rightOptionDeviceMask
            )
        case .leftOption:
            return ModifierTarget(
                keyCode: UInt16(kVK_Option),
                flag: .option,
                sideDeviceMask: leftOptionDeviceMask,
                combinedSideDeviceMask: leftOptionDeviceMask | rightOptionDeviceMask
            )
        case .rightCommand:
            return ModifierTarget(
                keyCode: UInt16(kVK_RightCommand),
                flag: .command,
                sideDeviceMask: rightCommandDeviceMask,
                combinedSideDeviceMask: leftCommandDeviceMask | rightCommandDeviceMask
            )
        case .customChord:
            return nil
        }
    }
}

/// Dedicated AppKit event monitor for single-modifier voice dictation triggers and
/// active-session Escape cancellation.
///
/// Uses `NSEvent.addGlobalMonitorForEvents` and `NSEvent.addLocalMonitorForEvents` without
/// touching `EventTapEngine`, so text-expansion latency and event-tap stability remain
/// unaffected and hold-to-talk continues working even when text expansion is paused.
///
/// Note on Escape pass-through: AppKit global event monitors observe events passively and
/// cannot swallow them. Pressing Escape while recording cancels DevType dictation and also
/// delivers Escape to the frontmost application.
public final class VoiceHotkeyMonitor {
    /// Short debounce window to distinguish a hold-to-talk gesture from a modifier chord.
    static let holdDebounceInterval: TimeInterval = 0.12

    public var onHoldStart: (() -> Void)?
    public var onHoldRelease: (() -> Void)?
    public var onToggle: (() -> Void)?
    public var onCancel: (() -> Void)?

    private var stateMachine = VoiceModifierTriggerStateMachine()
    private var globalModifierMonitor: Any?
    private var localModifierMonitor: Any?
    private var globalEscapeMonitor: Any?
    private var localEscapeMonitor: Any?
    private var debounceWorkItem: DispatchWorkItem?
    private var sessionActive = false

    public init() {}

    deinit {
        shutdown()
    }

    var isModifierMonitoringActive: Bool {
        globalModifierMonitor != nil || localModifierMonitor != nil
    }

    var isEscapeMonitoringActive: Bool {
        globalEscapeMonitor != nil || localEscapeMonitor != nil
    }

    /// Reconfigures modifier monitoring for the current preference state.
    ///
    /// Tears down both global and local modifier monitors when shortcuts are disabled or
    /// when `Custom Chord` is selected (in which case `HotkeyManager` owns the chord).
    public func configure(
        preset: VoiceTriggerPreset,
        activationMode: VoiceActivationMode,
        shortcutsDisabled: Bool
    ) {
        teardownModifierMonitors()
        stateMachine.reset(preset: preset, activationMode: activationMode)

        guard !shortcutsDisabled, preset.isSingleModifierPreset else {
            return
        }

        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleModifierMonitorEvent(event)
        }
        localModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleModifierMonitorEvent(event)
            return event
        }
    }

    /// Installs or removes the temporary Escape `.keyDown` monitors for an active voice session.
    ///
    /// Escape monitors are installed only while a voice session is active and removed
    /// immediately when the session finishes or cancels. Global `NSEvent` monitors cannot
    /// swallow key events, so pressing Escape cancels dictation while also reaching the
    /// frontmost app.
    public func setSessionActive(_ active: Bool) {
        guard sessionActive != active else { return }
        sessionActive = active
        if active {
            installEscapeMonitors()
        } else {
            teardownEscapeMonitors()
        }
    }

    /// Tears down all global and local `NSEvent` monitors and pending timers.
    /// Call on app termination.
    public func shutdown() {
        teardownModifierMonitors()
        teardownEscapeMonitors()
        sessionActive = false
        stateMachine.reset()
    }

    // MARK: - Event handling

    private func handleModifierMonitorEvent(_ event: NSEvent) {
        let action: VoiceModifierTriggerStateMachine.Action
        switch event.type {
        case .flagsChanged:
            action = stateMachine.handleFlagsChanged(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags
            )
        case .keyDown:
            action = stateMachine.handleKeyDown()
        default:
            return
        }
        perform(action)
    }

    private func handleEscapeEvent(_ event: NSEvent) -> Bool {
        guard sessionActive, event.keyCode == UInt16(kVK_Escape) else { return false }
        let action = stateMachine.suppressActiveHoldUntilRelease()
        perform(action)
        onCancel?()
        return true
    }

    private func perform(_ action: VoiceModifierTriggerStateMachine.Action) {
        switch action {
        case .none:
            break
        case .scheduleHoldDebounce(let token):
            cancelDebounceTimer()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.debounceWorkItem = nil
                let next = self.stateMachine.handleDebounceFired(token: token)
                self.perform(next)
            }
            debounceWorkItem = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.holdDebounceInterval,
                execute: work
            )
        case .cancelHoldDebounce:
            cancelDebounceTimer()
        case .startHold:
            onHoldStart?()
        case .stopHold:
            onHoldRelease?()
        case .toggle:
            onToggle?()
        }
    }

    // MARK: - Monitor lifecycle

    private func installEscapeMonitors() {
        teardownEscapeMonitors()
        // Global monitors cannot swallow events: pressing Escape cancels dictation while
        // also passing Escape through to the frontmost app.
        globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            _ = self?.handleEscapeEvent(event)
        }
        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.handleEscapeEvent(event) == true {
                return nil
            }
            return event
        }
    }

    private func teardownModifierMonitors() {
        cancelDebounceTimer()
        if let globalModifierMonitor {
            NSEvent.removeMonitor(globalModifierMonitor)
            self.globalModifierMonitor = nil
        }
        if let localModifierMonitor {
            NSEvent.removeMonitor(localModifierMonitor)
            self.localModifierMonitor = nil
        }
    }

    private func teardownEscapeMonitors() {
        if let globalEscapeMonitor {
            NSEvent.removeMonitor(globalEscapeMonitor)
            self.globalEscapeMonitor = nil
        }
        if let localEscapeMonitor {
            NSEvent.removeMonitor(localEscapeMonitor)
            self.localEscapeMonitor = nil
        }
    }

    private func cancelDebounceTimer() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
    }
}
