import AppKit
import Carbon.HIToolbox
import CoreGraphics
import ExpanderEngine

/// Coordinates DevType's non-activating, caret-anchored inline trigger autocomplete popup
/// (`TriggerAutocompletePanel`).
///
/// Key invariants:
/// - Never activates DevType, never takes key focus, and never suspends `EventTapEngine` matching.
/// - All `TapRunLoopThread` hooks (`handleTapKeyDown`, `handleTapMouseDown`, `handleBufferEvent`)
///   execute strictly under `UnfairLock` with zero AppKit calls, zero AX IPC, and zero synchronous
///   main-thread waits.
/// - No key is taken until the panel shows the current candidates (`TapState.isOnScreen`). A key
///   pressed before that reaches the app untouched.
/// - While visible:
///   - `Up` / `Down` move selection and return `.consumeKeepBuffer` (caret stays put in host app).
///   - `Tab` / `Return` (per `TriggerAutocompletePreferences.acceptKey`) and optional `⌘1`–`⌘9`
///     accept the candidate, return `.consumeResetBuffer`, and expand via `EventTapEngine`.
///   - `Escape` dismisses without leaking Escape to the host app (`.consumeResetBuffer`).
///   - Other keys pass through (`.ignore`) so continued typing/Backspace narrows the list in place.
/// - Suppresses `ProactiveCompletionCoordinator` and `PassiveCaretOverlayCoordinator` while active,
///   and dismisses immediately on modal overlay open, mouse click, app switch, Secure Input, or mute.
final class TriggerAutocompleteCoordinator: @unchecked Sendable {
    static let shared = TriggerAutocompleteCoordinator()

    static let upArrowKeyCode = Int64(kVK_UpArrow)
    static let downArrowKeyCode = Int64(kVK_DownArrow)
    static let tabKeyCode = Int64(kVK_Tab)
    static let returnKeyCode = Int64(kVK_Return)
    static let keypadEnterKeyCode = Int64(kVK_ANSI_KeypadEnter)
    static let escapeKeyCode = Int64(kVK_Escape)
    static let commandDigitKeyCodes: [Int64] = [
        Int64(kVK_ANSI_1),
        Int64(kVK_ANSI_2),
        Int64(kVK_ANSI_3),
        Int64(kVK_ANSI_4),
        Int64(kVK_ANSI_5),
        Int64(kVK_ANSI_6),
        Int64(kVK_ANSI_7),
        Int64(kVK_ANSI_8),
        Int64(kVK_ANSI_9)
    ]

    typealias AnchorResolver = (
        _ preferredElement: AXUIElement?,
        _ completion: @escaping (CaretAnchorResolver.Outcome) -> Void
    ) -> Void

    private struct TapState {
        var typedPrefix: String = ""
        var candidates: [TriggerPrefixCandidate] = []
        var selectedIndex: Int = 0
        var context: EventTapEngine.FrontmostContext?
        var generation: UInt64 = 0
        /// The generation the panel last drew. Typing bumps `generation` on the tap thread, and the
        /// main thread catches up here once the matching list is on screen.
        var presentedGeneration: UInt64?

        var isActive: Bool { !candidates.isEmpty }
        /// True only while the user can see exactly these candidates.
        var isOnScreen: Bool { isActive && presentedGeneration == generation }
    }

    private let stateLock = UnfairLock()
    private var tapState = TapState()

    private let loc: LocalizationManager
    private let isSecureInputActive: @Sendable () -> Bool
    private let isFrontmostAppMuted: () -> Bool
    private let isModalOverlayActive: () -> Bool
    private let acceptKeyProvider: @Sendable () -> TriggerAutocompleteAcceptKey
    private let numberShortcutsEnabledProvider: @Sendable () -> Bool
    private let anchorResolver: AnchorResolver
    private let screensProvider: () -> [CaretAnchorResolver.ScreenDescriptor]
    private let presentPanelHandler: (TriggerAutocompletePanel) -> Void
    private let expandCandidateHandler: (
        TriggerPrefixCandidate,
        String,
        EventTapEngine.FrontmostContext?,
        InputQuiescenceGuard
    ) -> Void
    private let armInputGuard: @Sendable () -> InputQuiescenceGuard
    private let onBecameActive: () -> Void
    private let notificationCenter: NotificationCenter

    private var panel: TriggerAutocompletePanel?
    private var cachedAnchorRect: CGRect?
    private var appSwitchObserver: NSObjectProtocol?
    private(set) var lastDismissReason: TriggerAutocompleteDismissReason?

    init(
        loc: LocalizationManager = .shared,
        isSecureInputActive: @escaping @Sendable () -> Bool = {
            AXContextChecker.isSecureEventInputEnabledLive()
        },
        isFrontmostAppMuted: @escaping () -> Bool = {
            guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
                return false
            }
            return AppMuteStore.shared.isMuted(bundleID)
        },
        isModalOverlayActive: @escaping () -> Bool = {
            InteractiveOverlayCoordinator.shared.activeSession != nil
        },
        acceptKeyProvider: @escaping @Sendable () -> TriggerAutocompleteAcceptKey = {
            TriggerAutocompletePreferences.acceptKey
        },
        numberShortcutsEnabledProvider: @escaping @Sendable () -> Bool = {
            TriggerAutocompletePreferences.isNumberShortcutsEnabled
        },
        anchorResolver: @escaping AnchorResolver = { preferredElement, completion in
            CaretAnchorResolver.resolve(preferredElement: preferredElement, completion: completion)
        },
        screensProvider: @escaping () -> [CaretAnchorResolver.ScreenDescriptor] = {
            CaretAnchorResolver.ScreenDescriptor.captureCurrentScreens()
        },
        presentPanel: @escaping (TriggerAutocompletePanel) -> Void = { panel in
            panel.orderFrontPassively()
        },
        expandCandidate: @escaping (
            TriggerPrefixCandidate,
            String,
            EventTapEngine.FrontmostContext?,
            InputQuiescenceGuard
        ) -> Void = { candidate, typedPrefix, context, acceptedInput in
            EventTapEngine.shared.expandFromTriggerAutocomplete(
                snippetID: candidate.snippetID,
                typedPrefix: typedPrefix,
                focusPID: context?.processID,
                context: context,
                acceptedInput: acceptedInput
            )
        },
        armInputGuard: @escaping @Sendable () -> InputQuiescenceGuard = {
            EventTapEngine.shared.inputClock.arm()
        },
        onBecameActive: @escaping () -> Void = {
            PassiveCaretOverlayCoordinator.shared.dismiss(reason: .explicit)
        },
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        installAppSwitchObserver: Bool = true
    ) {
        self.loc = loc
        self.isSecureInputActive = isSecureInputActive
        self.isFrontmostAppMuted = isFrontmostAppMuted
        self.isModalOverlayActive = isModalOverlayActive
        self.acceptKeyProvider = acceptKeyProvider
        self.numberShortcutsEnabledProvider = numberShortcutsEnabledProvider
        self.anchorResolver = anchorResolver
        self.screensProvider = screensProvider
        self.presentPanelHandler = presentPanel
        self.expandCandidateHandler = expandCandidate
        self.armInputGuard = armInputGuard
        self.onBecameActive = onBecameActive
        self.notificationCenter = notificationCenter

        if installAppSwitchObserver {
            appSwitchObserver = notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.dismiss(reason: .appSwitch)
            }
        }
    }

    deinit {
        if let appSwitchObserver {
            notificationCenter.removeObserver(appSwitchObserver)
        }
    }

    /// Thread-safe snapshot of whether the trigger autocomplete popup is currently active.
    var isActive: Bool {
        stateLock.withLock { tapState.isActive }
    }

    /// Thread-safe snapshot of the currently highlighted row index.
    var currentSelectedIndex: Int {
        stateLock.withLock { tapState.selectedIndex }
    }

    /// Thread-safe snapshot of the current candidates.
    var currentCandidates: [TriggerPrefixCandidate] {
        stateLock.withLock { tapState.candidates }
    }

    /// Live panel reference for main-thread inspection and testing.
    var activePanel: TriggerAutocompletePanel? {
        panel
    }

    /// Installs all lock-guarded tap-thread hooks onto `engine`.
    func installTapHooks(on engine: EventTapEngine = .shared) {
        engine.onTriggerAutocompleteKey = { [weak self] keyCode, flags, isAutorepeat in
            self?.handleTapKeyDown(keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat)
                ?? .ignore
        }
        engine.onTriggerAutocompleteMouseDown = { [weak self] in
            self?.handleTapMouseDown()
        }
        engine.onTriggerAutocompleteBufferChanged = { [weak self] event in
            self?.handleBufferEvent(event)
        }
        engine.isTriggerAutocompleteVisibleProvider = { [weak self] in
            self?.isActive ?? false
        }
    }

    /// Presents or updates the popup on the main thread (also usable directly by tests).
    func present(
        prefix: String,
        candidates: [TriggerPrefixCandidate],
        context: EventTapEngine.FrontmostContext? = nil
    ) {
        let bounded = Array(candidates.prefix(TriggerAutocompletePanel.maxVisibleRows))
        guard !bounded.isEmpty else {
            dismiss(reason: .noCandidates)
            return
        }
        let generation: UInt64 = stateLock.withLock {
            tapState.generation &+= 1
            tapState.typedPrefix = prefix
            tapState.candidates = bounded
            tapState.selectedIndex = min(tapState.selectedIndex, bounded.count - 1)
            tapState.context = context
            return tapState.generation
        }
        let selected = stateLock.withLock { tapState.selectedIndex }
        if Thread.isMainThread {
            applyPresentationOnMain(
                generation: generation,
                candidates: bounded,
                selectedIndex: selected
            )
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.applyPresentationOnMain(
                    generation: generation,
                    candidates: bounded,
                    selectedIndex: selected
                )
            }
        }
    }

    /// Dismisses any visible autocomplete popup and clears tap-thread state.
    func dismiss(reason: TriggerAutocompleteDismissReason = .explicit) {
        stateLock.withLock {
            tapState.generation &+= 1
            tapState.typedPrefix = ""
            tapState.candidates = []
            tapState.selectedIndex = 0
            tapState.context = nil
        }
        let teardown = { [weak self] in
            guard let self else { return }
            self.lastDismissReason = reason
            self.cachedAnchorRect = nil
            if let panel = self.panel {
                panel.orderOut(nil)
                panel.close()
                self.panel = nil
            }
        }
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.async(execute: teardown)
        }
    }

    // MARK: - Event-tap thread callbacks (zero AppKit, zero AX IPC)

    /// Lock-guarded buffer update handler called synchronously on `TapRunLoopThread`.
    func handleBufferEvent(_ event: TriggerAutocompleteBufferEvent) {
        switch event {
        case .updated(let prefix, let candidates, let context):
            let bounded = Array(candidates.prefix(TriggerAutocompletePanel.maxVisibleRows))
            guard !bounded.isEmpty else {
                handleBufferEvent(.dismissed(reason: .noCandidates))
                return
            }
            let (generation, selectedIndex): (UInt64, Int) = stateLock.withLock {
                let previousSelectedID: UUID? = tapState.candidates.indices.contains(tapState.selectedIndex)
                    ? tapState.candidates[tapState.selectedIndex].snippetID
                    : nil
                tapState.generation &+= 1
                tapState.typedPrefix = prefix
                tapState.candidates = bounded
                tapState.context = context
                if let previousSelectedID,
                   let preserved = bounded.firstIndex(where: { $0.snippetID == previousSelectedID }) {
                    tapState.selectedIndex = preserved
                } else {
                    tapState.selectedIndex = 0
                }
                return (tapState.generation, tapState.selectedIndex)
            }
            DispatchQueue.main.async { [weak self] in
                self?.applyPresentationOnMain(
                    generation: generation,
                    candidates: bounded,
                    selectedIndex: selectedIndex
                )
            }

        case .dismissed(let reason):
            let hadActive: Bool = stateLock.withLock {
                guard tapState.isActive else { return false }
                tapState.generation &+= 1
                tapState.typedPrefix = ""
                tapState.candidates = []
                tapState.selectedIndex = 0
                tapState.context = nil
                return true
            }
            guard hadActive else { return }
            DispatchQueue.main.async { [weak self] in
                self?.dismiss(reason: reason)
            }
        }
    }

    /// Lock-guarded key handler invoked directly from `EventTapEngine.handleTapEvent`.
    func handleTapKeyDown(
        keyCode: Int64,
        flags: CGEventFlags,
        isAutorepeat: Bool
    ) -> TriggerAutocompleteKeyDecision {
        let modifierMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let hasNoModifiers = flags.isDisjoint(with: modifierMask)

        // Up / Down arrows move selection without moving the host app's caret or clearing `ringBuffer`.
        if hasNoModifiers && (keyCode == Self.downArrowKeyCode || keyCode == Self.upArrowKeyCode) {
            let delta = keyCode == Self.downArrowKeyCode ? 1 : -1
            let update: (UInt64, [TriggerPrefixCandidate], Int)? = stateLock.withLock {
                guard tapState.isOnScreen else { return nil }
                let count = tapState.candidates.count
                tapState.selectedIndex = (tapState.selectedIndex + delta + count) % count
                return (tapState.generation, tapState.candidates, tapState.selectedIndex)
            }
            guard let (generation, candidates, selectedIndex) = update else {
                return .ignore
            }
            DispatchQueue.main.async { [weak self] in
                self?.applyHighlightOnMain(
                    generation: generation,
                    candidates: candidates,
                    selectedIndex: selectedIndex
                )
            }
            return .consumeKeepBuffer
        }

        // Bare Escape dismisses without leaking Escape to the host application.
        if !isAutorepeat && hasNoModifiers && keyCode == Self.escapeKeyCode {
            let dismissed: Bool = stateLock.withLock {
                guard tapState.isOnScreen else { return false }
                tapState.generation &+= 1
                tapState.typedPrefix = ""
                tapState.candidates = []
                tapState.selectedIndex = 0
                tapState.context = nil
                return true
            }
            guard dismissed else { return .ignore }
            DispatchQueue.main.async { [weak self] in
                self?.dismiss(reason: .escapeKey)
            }
            return .consumeResetBuffer
        }

        // Bare Tab or Return/Enter accepts the highlighted candidate according to user preference.
        let acceptKey = acceptKeyProvider()
        let isTabAccept = acceptKey.acceptsTab && keyCode == Self.tabKeyCode
        let isReturnAccept = acceptKey.acceptsReturn
            && (keyCode == Self.returnKeyCode || keyCode == Self.keypadEnterKeyCode)
        if !isAutorepeat && hasNoModifiers && (isTabAccept || isReturnAccept) {
            return acceptCandidateFromTap(at: nil)
        }

        // Optional Command+1 through Command+9 direct candidate acceptance.
        if !isAutorepeat,
           numberShortcutsEnabledProvider(),
           flags.contains(.maskCommand),
           flags.isDisjoint(with: [.maskAlternate, .maskControl, .maskShift]),
           let digitIndex = Self.commandDigitKeyCodes.firstIndex(of: keyCode) {
            return acceptCandidateFromTap(at: digitIndex)
        }

        return .ignore
    }

    /// Lock-guarded mouse-down handler invoked directly from `EventTapEngine.handleTapEvent`.
    func handleTapMouseDown() {
        let hadActive: Bool = stateLock.withLock {
            guard tapState.isActive else { return false }
            tapState.generation &+= 1
            tapState.typedPrefix = ""
            tapState.candidates = []
            tapState.selectedIndex = 0
            tapState.context = nil
            return true
        }
        guard hadActive else { return }
        DispatchQueue.main.async { [weak self] in
            self?.dismiss(reason: .mouseDown)
        }
    }

    // MARK: - Private helpers

    private func acceptCandidateFromTap(at explicitIndex: Int?) -> TriggerAutocompleteKeyDecision {
        if isSecureInputActive() {
            let hadActive: Bool = stateLock.withLock {
                guard tapState.isActive else { return false }
                tapState.generation &+= 1
                tapState.typedPrefix = ""
                tapState.candidates = []
                tapState.selectedIndex = 0
                tapState.context = nil
                return true
            }
            if hadActive {
                DispatchQueue.main.async { [weak self] in
                    self?.dismiss(reason: .secureInput)
                }
            }
            return .ignore
        }

        let payload: (TriggerPrefixCandidate, String, EventTapEngine.FrontmostContext?)? = stateLock.withLock {
            guard tapState.isOnScreen else { return nil }
            let targetIndex = explicitIndex ?? tapState.selectedIndex
            guard tapState.candidates.indices.contains(targetIndex) else { return nil }
            let chosen = tapState.candidates[targetIndex]
            let prefix = tapState.typedPrefix
            let context = tapState.context
            tapState.generation &+= 1
            tapState.typedPrefix = ""
            tapState.candidates = []
            tapState.selectedIndex = 0
            tapState.context = nil
            return (chosen, prefix, context)
        }
        guard let (candidate, prefix, context) = payload else {
            return .ignore
        }

        let acceptedInput = armInputGuard()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dismiss(reason: .accepted)
            self.expandCandidateHandler(candidate, prefix, context, acceptedInput)
        }
        return .consumeResetBuffer
    }

    private func markPresented(generation: UInt64) {
        stateLock.withLock { tapState.presentedGeneration = generation }
    }

    private func applyHighlightOnMain(
        generation: UInt64,
        candidates: [TriggerPrefixCandidate],
        selectedIndex: Int
    ) {
        let isCurrent = stateLock.withLock { tapState.generation == generation && tapState.isActive }
        guard isCurrent, let panel else { return }
        panel.update(
            candidates: candidates,
            selectedIndex: selectedIndex,
            acceptKey: acceptKeyProvider(),
            showNumberShortcuts: numberShortcutsEnabledProvider(),
            loc: loc
        )
    }

    private func applyPresentationOnMain(
        generation: UInt64,
        candidates: [TriggerPrefixCandidate],
        selectedIndex: Int
    ) {
        let isCurrent = stateLock.withLock { tapState.generation == generation && tapState.isActive }
        guard isCurrent else { return }
        guard !isSecureInputActive() else {
            dismiss(reason: .secureInput)
            return
        }
        guard !isFrontmostAppMuted() else {
            dismiss(reason: .mutedApp)
            return
        }
        guard !isModalOverlayActive() else {
            dismiss(reason: .modalOverlayOpened)
            return
        }

        onBecameActive()

        if let existingPanel = panel {
            existingPanel.update(
                candidates: candidates,
                selectedIndex: selectedIndex,
                acceptKey: acceptKeyProvider(),
                showNumberShortcuts: numberShortcutsEnabledProvider(),
                loc: loc
            )
            existingPanel.position(anchorRect: cachedAnchorRect, screens: screensProvider())
            presentPanelHandler(existingPanel)
            markPresented(generation: generation)
            return
        }

        anchorResolver(nil) { [weak self] outcome in
            let apply = { [weak self] in
                guard let self else { return }
                let stillCurrent = self.stateLock.withLock {
                    self.tapState.generation == generation && self.tapState.isActive
                }
                guard stillCurrent else { return }
                guard !self.isSecureInputActive() else {
                    self.dismiss(reason: .secureInput)
                    return
                }
                guard !self.isFrontmostAppMuted() else {
                    self.dismiss(reason: .mutedApp)
                    return
                }
                guard !self.isModalOverlayActive() else {
                    self.dismiss(reason: .modalOverlayOpened)
                    return
                }

                let popup = self.panel ?? TriggerAutocompletePanel(loc: self.loc)
                self.panel = popup
                self.cachedAnchorRect = outcome.anchor?.appKitRect
                popup.update(
                    candidates: candidates,
                    selectedIndex: selectedIndex,
                    acceptKey: self.acceptKeyProvider(),
                    showNumberShortcuts: self.numberShortcutsEnabledProvider(),
                    loc: self.loc
                )
                popup.position(anchorRect: self.cachedAnchorRect, screens: self.screensProvider())
                self.presentPanelHandler(popup)
                self.markPresented(generation: generation)
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
    }
}
