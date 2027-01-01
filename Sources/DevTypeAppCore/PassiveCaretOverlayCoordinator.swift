import AppKit
import CoreGraphics
import ExpanderEngine

/// Coordinates DevType's passive caret HUD lane (`GhostTextHUDPanel`) completely independently
/// from `InteractiveOverlayCoordinator`.
///
/// Key invariants:
/// - Never suspends `EventTapEngine` snippet matching and never takes key focus.
/// - Stays disabled during Secure Event Input, in muted frontmost apps, and while a modal
///   interactive overlay is active.
/// - Runs tap-thread key/mouse decisions strictly under `UnfairLock` with zero AppKit or AX IPC,
///   dispatching UI updates and completion insertion asynchronously to the main queue.
/// - Consumes bare `Tab` (keyCode 48) to accept and bare `Esc` (keyCode 53) to dismiss; dismisses
///   naturally on mouse down, app switch, modal overlay open, or any non-accepting keystroke.
final class PassiveCaretOverlayCoordinator: @unchecked Sendable {
    static let shared = PassiveCaretOverlayCoordinator()

    static let tabKeyCode: Int64 = 48
    static let escapeKeyCode: Int64 = 53
    static let defaultTypingPauseDelay: TimeInterval = 0.25

    enum DismissReason: Equatable, Sendable {
        case accepted
        case escapeKey
        case otherKeystroke
        case mouseDown
        case appSwitch
        case modalOverlayOpened
        case secureInput
        case mutedApp
        case explicit
    }

    struct Suggestion: Equatable, Sendable {
        let id: UUID
        let text: String
        let sourceSelection: String?

        init(id: UUID = UUID(), text: String, sourceSelection: String? = nil) {
            self.id = id
            self.text = text
            self.sourceSelection = sourceSelection
        }
    }

    typealias AnchorResolver = (
        _ preferredElement: AXUIElement?,
        _ completion: @escaping (CaretAnchorResolver.Outcome) -> Void
    ) -> Void

    private let stateLock = UnfairLock()
    private var activeSuggestion: Suggestion?
    private var hasPendingPauseWork = false

    private let loc: LocalizationManager
    private let isSecureInputActive: @Sendable () -> Bool
    private let isFrontmostAppMuted: () -> Bool
    private let isModalOverlayActive: () -> Bool
    private let anchorResolver: AnchorResolver
    private let screensProvider: () -> [CaretAnchorResolver.ScreenDescriptor]
    private let presentPanelHandler: (GhostTextHUDPanel) -> Void
    private let insertCompletionHandler: (Suggestion) -> Void
    private let notificationCenter: NotificationCenter

    private var panel: GhostTextHUDPanel?
    private var appSwitchObserver: NSObjectProtocol?
    private var pauseWorkItem: DispatchWorkItem?
    private var presentationGeneration: UInt64 = 0
    private(set) var lastDismissReason: DismissReason?

    init(
        loc: LocalizationManager = .shared,
        isSecureInputActive: @escaping @Sendable () -> Bool = {
            AXContextChecker.isSecureEventInputEnabledLive()
        },
        isFrontmostAppMuted: @escaping () -> Bool = {
            guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
                return false
            }
            return AppMuteStore.shared.isMutedInCurrentContext(bundleID)
        },
        isModalOverlayActive: @escaping () -> Bool = {
            InteractiveOverlayCoordinator.shared.activeSession != nil
        },
        anchorResolver: @escaping AnchorResolver = { preferredElement, completion in
            CaretAnchorResolver.resolve(preferredElement: preferredElement, completion: completion)
        },
        screensProvider: @escaping () -> [CaretAnchorResolver.ScreenDescriptor] = {
            CaretAnchorResolver.ScreenDescriptor.captureCurrentScreens()
        },
        presentPanel: @escaping (GhostTextHUDPanel) -> Void = { panel in
            panel.orderFrontPassively()
        },
        insertCompletion: @escaping (Suggestion) -> Void = { suggestion in
            let origin: AIPromptLeakGuard.PayloadOrigin = suggestion.sourceSelection.map {
                .aiResult(sourceSelection: $0)
            } ?? .authoredText
            EventTapEngine.shared.injectAITransformResult(
                text: suggestion.text,
                sourceApp: nil,
                origin: origin,
                completion: nil
            )
        },
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        installAppSwitchObserver: Bool = true
    ) {
        self.loc = loc
        self.isSecureInputActive = isSecureInputActive
        self.isFrontmostAppMuted = isFrontmostAppMuted
        self.isModalOverlayActive = isModalOverlayActive
        self.anchorResolver = anchorResolver
        self.screensProvider = screensProvider
        self.presentPanelHandler = presentPanel
        self.insertCompletionHandler = insertCompletion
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

    /// Thread-safe snapshot of whether a passive ghost-text pill is currently armed/visible.
    var isActive: Bool {
        stateLock.withLock { activeSuggestion != nil }
    }

    /// The live `GhostTextHUDPanel` when currently visible (main-thread inspection / testing).
    var activePanel: GhostTextHUDPanel? {
        panel
    }

    /// Installs the lock-guarded key and mouse-down hooks onto `engine`.
    func installTapHooks(on engine: EventTapEngine = .shared) {
        engine.onPassiveOverlayKey = { [weak self] keyCode, flags, isAutorepeat in
            self?.handleTapKeyDown(keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat)
                ?? .ignore
        }
        engine.onPassiveOverlayMouseDown = { [weak self] in
            self?.handleTapMouseDown()
        }
    }

    /// Schedules a passive ghost-text suggestion after typing pauses so no persistent floating
    /// widget obstructs compact composer controls while the user is actively typing.
    func scheduleSuggestionAfterPause(
        _ suggestion: Suggestion,
        delay: TimeInterval = defaultTypingPauseDelay,
        preferredElement: AXUIElement? = nil
    ) {
        let schedule = { [weak self] in
            guard let self else { return }
            self.pauseWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stateLock.withLock { self.hasPendingPauseWork = false }
                self.presentSuggestion(suggestion, preferredElement: preferredElement)
            }
            self.pauseWorkItem = work
            self.stateLock.withLock { self.hasPendingPauseWork = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
        }
        if Thread.isMainThread {
            schedule()
        } else {
            DispatchQueue.main.async(execute: schedule)
        }
    }

    /// Presents a passive ghost-text pill beside the active caret (or falls back to
    /// `FloatingPanelChrome.positionNearTop` when caret bounds are unavailable).
    /// Respects Secure Event Input, muted frontmost app, and active modal overlay guards.
    func presentSuggestion(
        _ suggestion: Suggestion,
        preferredElement: AXUIElement? = nil
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.presentSuggestion(suggestion, preferredElement: preferredElement)
            }
            return
        }

        pauseWorkItem?.cancel()
        pauseWorkItem = nil
        stateLock.withLock { hasPendingPauseWork = false }

        let trimmed = suggestion.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dismiss(reason: .explicit)
            return
        }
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

        presentationGeneration &+= 1
        let generation = presentationGeneration

        anchorResolver(preferredElement) { [weak self] outcome in
            let apply = { [weak self] in
                guard let self, self.presentationGeneration == generation else { return }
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

                let hud = self.panel ?? GhostTextHUDPanel(loc: self.loc)
                self.panel = hud
                hud.updateSuggestion(suggestion.text, loc: self.loc)
                hud.position(anchorRect: outcome.anchor?.appKitRect, screens: self.screensProvider())
                self.stateLock.withLock {
                    self.activeSuggestion = suggestion
                }
                self.presentPanelHandler(hud)
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
    }

    /// Dismisses any active ghost-text pill and cancels any pending typing-pause suggestion.
    func dismiss(reason: DismissReason = .explicit) {
        stateLock.withLock {
            activeSuggestion = nil
            hasPendingPauseWork = false
        }
        let teardown = { [weak self] in
            guard let self else { return }
            self.presentationGeneration &+= 1
            self.pauseWorkItem?.cancel()
            self.pauseWorkItem = nil
            self.lastDismissReason = reason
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

    /// Lock-guarded key handler invoked directly from `EventTapEngine.handleTapEvent`.
    /// - Bare `Tab` (48): consumes key, dismisses pill, inserts completion asynchronously on main.
    /// - Bare `Esc` (53): consumes key, dismisses pill without leaking `Esc` to the host app.
    /// - Any other keystroke: dismisses pill asynchronously and returns `.passThrough`.
    func handleTapKeyDown(
        keyCode: Int64,
        flags: CGEventFlags,
        isAutorepeat: Bool
    ) -> PassiveOverlayKeyDecision {
        let modifierMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let isBareKey = !isAutorepeat && flags.isDisjoint(with: modifierMask)

        if isBareKey && keyCode == Self.tabKeyCode {
            if isSecureInputActive() {
                let hadActive = stateLock.withLock { () -> Bool in
                    let wasActive = activeSuggestion != nil
                    activeSuggestion = nil
                    return wasActive
                }
                if hadActive {
                    DispatchQueue.main.async { [weak self] in
                        self?.dismiss(reason: .secureInput)
                    }
                    return .passThrough
                }
                return .ignore
            }
            let accepted: Suggestion? = stateLock.withLock {
                guard let current = activeSuggestion else { return nil }
                activeSuggestion = nil
                return current
            }
            guard let accepted else { return .ignore }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.dismiss(reason: .accepted)
                self.insertCompletionHandler(accepted)
            }
            return .consume
        }

        if isBareKey && keyCode == Self.escapeKeyCode {
            let dismissed: Bool = stateLock.withLock {
                guard activeSuggestion != nil else { return false }
                activeSuggestion = nil
                return true
            }
            guard dismissed else { return .ignore }
            DispatchQueue.main.async { [weak self] in
                self?.dismiss(reason: .escapeKey)
            }
            return .consume
        }

        // Any other real keystroke dismisses a stale pill and passes through untouched so typing
        // and snippet matching continue without interruption.
        let (dismissed, cancelPause): (Bool, Bool) = stateLock.withLock {
            let wasActive = activeSuggestion != nil
            activeSuggestion = nil
            let wasPending = hasPendingPauseWork
            hasPendingPauseWork = false
            return (wasActive, wasPending)
        }
        if dismissed {
            DispatchQueue.main.async { [weak self] in
                self?.dismiss(reason: .otherKeystroke)
            }
            return .passThrough
        }

        // Only dispatch to main if a typing-pause timer is actually pending.
        if cancelPause {
            DispatchQueue.main.async { [weak self] in
                self?.pauseWorkItem?.cancel()
                self?.pauseWorkItem = nil
            }
        }
        return .ignore
    }

    /// Lock-guarded mouse-down handler invoked directly from `EventTapEngine.handleTapEvent`.
    func handleTapMouseDown() {
        let (hadActive, cancelPause): (Bool, Bool) = stateLock.withLock {
            let wasActive = activeSuggestion != nil
            activeSuggestion = nil
            let wasPending = hasPendingPauseWork
            hasPendingPauseWork = false
            return (wasActive, wasPending)
        }
        if hadActive {
            DispatchQueue.main.async { [weak self] in
                self?.dismiss(reason: .mouseDown)
            }
        } else if cancelPause {
            DispatchQueue.main.async { [weak self] in
                self?.pauseWorkItem?.cancel()
                self?.pauseWorkItem = nil
            }
        }
    }
}
