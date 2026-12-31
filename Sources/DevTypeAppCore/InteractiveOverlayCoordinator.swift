import AppKit
import ExpanderEngine

/// Single lifecycle, window-ordering, dismissal, and focus-handoff coordinator for DevType's
/// four interactive floating overlays (`FillInPanel`, `InlineSearchPanel`, `AIActionPanel`,
/// and `AIPreviewPanel`).
///
/// External overlays (`aboveWindow == nil`) are configured as non-activating keyable panels
/// with `[.canJoinAllSpaces, .fullScreenAuxiliary, .transient]` and ordered through
/// `WindowOrdering.orderNonActivatingKey` without calling `NSApp.activate(ignoringOtherApps: true)`.
/// An external overlay hold on `AppActivationPolicyCoordinator` prevents background policy
/// transitions from activating titled windows or switching Spaces while the overlay is open.
///
/// In-app sheet overlays (`aboveWindow != nil`) keep their elevated modal level and activate
/// normally so they stay attached to their host DevType window.
final class InteractiveOverlayCoordinator {
    static let shared = InteractiveOverlayCoordinator()

    /// Collection behavior applied to every external interactive overlay so it appears above
    /// full-screen apps on any Space without pulling DevType's Space forward.
    static let externalOverlayCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .transient
    ]

    enum OverlayKind: String, Equatable, Sendable {
        case fillIn
        case inlineSearch
        case aiAction
        case aiPreview
        case conflictPicker
        case ghostText

        var orderingContext: String {
            switch self {
            case .fillIn: return "FillIn"
            case .inlineSearch: return "Palette"
            case .aiAction: return "AIAction"
            case .aiPreview: return "AIPreview"
            case .conflictPicker: return "ConflictPicker"
            case .ghostText: return "GhostText"
            }
        }

        var suspensionReason: String {
            switch self {
            case .fillIn: return "FillInPanel"
            case .inlineSearch: return "InlineSearchPanel"
            case .aiAction: return "AIActionPanel"
            case .aiPreview: return "AIPreviewPanel"
            case .conflictPicker: return "TriggerConflictPickerPanel"
            case .ghostText: return "GhostTextPanel"
            }
        }

        var defaultPresentationMode: PresentationMode {
            switch self {
            case .ghostText:
                return .passiveFloating
            case .fillIn, .inlineSearch, .aiAction, .aiPreview, .conflictPicker:
                return .modalKey
            }
        }
    }

    enum PresentationMode: String, Equatable, Sendable {
        case modalKey
        case passiveFloating
    }

    enum FocusHandoffMode: Equatable, Sendable {
        case submit
        case cancel
    }

    enum FocusHandoffResult: Equatable, Sendable {
        case restored
        case unavailable(SelectionReader.SourceUnavailability)
    }

    struct ActiveSession {
        let id: UUID
        let kind: OverlayKind
        let presentationMode: PresentationMode
        let panel: FormKeyablePanel
        let aboveWindow: NSWindow?
        let sourceApp: NSRunningApplication?
        let armedFocusPID: pid_t?

        var isExternalOverlay: Bool { aboveWindow == nil }
    }

    private struct ManagedSession {
        let publicSession: ActiveSession
        var matchingSuspension: EventTapEngine.MatchingSuspension?
        var overlayHoldID: UUID?
        var windowCloseObserver: NSObjectProtocol?
        var shouldIgnoreOutsideDismiss: (() -> Bool)?
        var onOutsideDismiss: (() -> Void)?
        var onSuperseded: (() -> Void)?
        var onWindowClosed: (() -> Void)?
        var onPassiveAccept: (() -> Void)?
        var onPassiveDismiss: (() -> Void)?
    }

    private struct PassiveTapState {
        var sessionID: UUID?
        var kind: OverlayKind?
    }

    typealias FocusRestorer = (
        _ sourceApp: NSRunningApplication?,
        _ targetPID: pid_t?,
        _ allowInitialThirdApp: Bool,
        _ maxPolls: Int,
        _ completion: @escaping (FocusHandoffResult) -> Void
    ) -> Void

    private let activationCoordinator: AppActivationPolicyCoordinator
    private let notificationCenter: NotificationCenter
    private let sourceAppProvider: () -> NSRunningApplication?
    private let suspendMatchingHandler: (String) -> EventTapEngine.MatchingSuspension
    private let activateAppHandler: () -> Void
    private let orderExternalOverlayHandler: (NSWindow, String) -> Void
    private let orderPassiveOverlayHandler: (NSWindow, String) -> Void
    private let orderInAppOverlayHandler: (NSWindow, String) -> Void
    private let installDismissWatchersEnabled: Bool
    private let focusRestorer: FocusRestorer

    private let dismissWatchers = PanelDismissWatchers()
    private let passiveTapLock = UnfairLock()
    private var passiveTapState = PassiveTapState()
    private var currentSession: ManagedSession?

    init(
        activationCoordinator: AppActivationPolicyCoordinator = .shared,
        notificationCenter: NotificationCenter = .default,
        sourceAppProvider: @escaping () -> NSRunningApplication? = {
            NSWorkspace.shared.frontmostApplication
        },
        suspendMatching: @escaping (String) -> EventTapEngine.MatchingSuspension = { reason in
            EventTapEngine.shared.suspendMatching(reason: reason)
        },
        activateApp: @escaping () -> Void = {
            NSApp.activate(ignoringOtherApps: true)
        },
        orderExternalOverlay: @escaping (NSWindow, String) -> Void = { window, context in
            WindowOrdering.orderNonActivatingKey(window, context: context)
        },
        orderPassiveOverlay: @escaping (NSWindow, String) -> Void = { window, context in
            WindowOrdering.orderNonActivatingFront(window, context: context)
        },
        orderInAppOverlay: @escaping (NSWindow, String) -> Void = { window, context in
            WindowOrdering.makeKeyAndOrderFront(window, context: context)
        },
        installDismissWatchers: Bool = true,
        focusRestorer: FocusRestorer? = nil
    ) {
        self.activationCoordinator = activationCoordinator
        self.notificationCenter = notificationCenter
        self.sourceAppProvider = sourceAppProvider
        self.suspendMatchingHandler = suspendMatching
        self.activateAppHandler = activateApp
        self.orderExternalOverlayHandler = orderExternalOverlay
        self.orderPassiveOverlayHandler = orderPassiveOverlay
        self.orderInAppOverlayHandler = orderInAppOverlay
        self.installDismissWatchersEnabled = installDismissWatchers
        self.focusRestorer = focusRestorer ?? Self.defaultFocusRestorer
    }

    deinit {
        if let session = currentSession {
            teardownManagedSession(session, closePanel: false)
            currentSession = nil
        }
    }

    var activeSession: ActiveSession? {
        currentSession?.publicSession
    }

    func isActive(kind: OverlayKind) -> Bool {
        guard let session = currentSession?.publicSession else { return false }
        return session.kind == kind && session.panel.isVisible
    }

    /// Constructs and configures a `FormKeyablePanel` for either an external floating overlay
    /// (`aboveWindow == nil`) or an in-app sheet overlay (`aboveWindow != nil`).
    ///
    /// `.passiveFloating` panels are non-keyable (`canBecomeKey == false`) and click-through
    /// (`ignoresMouseEvents == true`) so ghost-text completions never steal focus.
    func makePanel(
        contentRect: NSRect,
        keyboardPolicy: ModalSheetKeyboardPolicy,
        title: String,
        accessibilityLabel: String? = nil,
        aboveWindow: NSWindow? = nil,
        isResizable: Bool = false,
        presentationMode: PresentationMode = .modalKey
    ) -> FormKeyablePanel {
        var styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        if isResizable {
            styleMask.insert(.resizable)
        }
        let panel = FormKeyablePanel(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = keyboardPolicy
        DevTypeTheme.styleFloatingPanel(panel)
        panel.configureTitle(title)
        if let accessibilityLabel {
            panel.setAccessibilityLabel(accessibilityLabel)
        }
        panel.hidesOnDeactivate = false
        switch presentationMode {
        case .modalKey:
            panel.allowsKeyWindowStatus = true
            panel.becomesKeyOnlyIfNeeded = false
            panel.ignoresMouseEvents = false
        case .passiveFloating:
            panel.allowsKeyWindowStatus = false
            panel.takesMainWindowStatus = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.ignoresMouseEvents = true
        }
        if let aboveWindow {
            panel.level = FloatingPanelChrome.elevatedLevel(above: aboveWindow, defaultLevel: panel.level)
            panel.worksWhenModal = true
        } else {
            panel.collectionBehavior = Self.externalOverlayCollectionBehavior
        }
        return panel
    }

    /// Presents `panel` as the single active overlay, superseding any existing overlay.
    ///
    /// `.modalKey` overlays capture `sourceApp`/`armedFocusPID`, acquire matching suspension and
    /// (for external overlays) an `AppActivationPolicyCoordinator` overlay hold, order as a key
    /// window, and install the shared `PanelDismissWatchers`.
    ///
    /// `.passiveFloating` overlays stay non-keyable and click-through, skip matching suspension
    /// and `PanelDismissWatchers`, and order via `WindowOrdering.orderNonActivatingFront`.
    @discardableResult
    func present(
        kind: OverlayKind,
        panel: FormKeyablePanel,
        presentationMode: PresentationMode? = nil,
        aboveWindow: NSWindow? = nil,
        sourceApp: NSRunningApplication? = nil,
        armedFocusPID: pid_t? = nil,
        accessibleController: AccessiblePanelController? = nil,
        beforeOrder: (() -> Void)? = nil,
        afterOrder: (() -> Void)? = nil,
        shouldIgnoreOutsideDismiss: (() -> Bool)? = nil,
        onOutsideDismiss: (() -> Void)? = nil,
        onSuperseded: (() -> Void)? = nil,
        onWindowClosed: (() -> Void)? = nil,
        onPassiveAccept: (() -> Void)? = nil,
        onPassiveDismiss: (() -> Void)? = nil
    ) -> ActiveSession {
        if let previous = currentSession {
            currentSession = nil
            teardownManagedSession(previous, closePanel: true)
            previous.onSuperseded?()
        }
        PassiveCaretOverlayCoordinator.shared.dismiss(reason: .modalOverlayOpened)
        TriggerAutocompleteCoordinator.shared.dismiss(reason: .modalOverlayOpened)
        InlineRewriteBarPanel.close()

        let resolvedMode = presentationMode ?? kind.defaultPresentationMode

        if resolvedMode == .modalKey, let accessibleController {
            accessibleController.rebuildKeyViewLoop(in: panel)
        }

        let capturedSourceApp = sourceApp ?? (aboveWindow == nil ? sourceAppProvider() : nil)
        let capturedArmedPID = armedFocusPID ?? capturedSourceApp?.processIdentifier
        let suspension = resolvedMode == .modalKey
            ? suspendMatchingHandler(kind.suspensionReason)
            : nil
        let overlayHoldID = (resolvedMode == .modalKey && aboveWindow == nil)
            ? activationCoordinator.acquireOverlayHold(reason: kind.suspensionReason)
            : nil

        let sessionID = UUID()
        let publicSession = ActiveSession(
            id: sessionID,
            kind: kind,
            presentationMode: resolvedMode,
            panel: panel,
            aboveWindow: aboveWindow,
            sourceApp: capturedSourceApp,
            armedFocusPID: capturedArmedPID
        )

        let closeObserver = notificationCenter.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            self?.handlePanelWillClose(sessionID: sessionID)
        }

        currentSession = ManagedSession(
            publicSession: publicSession,
            matchingSuspension: suspension,
            overlayHoldID: overlayHoldID,
            windowCloseObserver: closeObserver,
            shouldIgnoreOutsideDismiss: shouldIgnoreOutsideDismiss,
            onOutsideDismiss: onOutsideDismiss,
            onSuperseded: onSuperseded,
            onWindowClosed: onWindowClosed,
            onPassiveAccept: onPassiveAccept,
            onPassiveDismiss: onPassiveDismiss
        )

        passiveTapLock.withLock {
            if resolvedMode == .passiveFloating {
                passiveTapState = PassiveTapState(sessionID: sessionID, kind: kind)
            } else {
                passiveTapState = PassiveTapState()
            }
        }

        beforeOrder?()

        switch resolvedMode {
        case .passiveFloating:
            panel.allowsKeyWindowStatus = false
            panel.takesMainWindowStatus = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            if aboveWindow == nil {
                panel.collectionBehavior = Self.externalOverlayCollectionBehavior
            }
            orderPassiveOverlayHandler(panel, kind.orderingContext)
        case .modalKey:
            if aboveWindow != nil {
                activateAppHandler()
                orderInAppOverlayHandler(panel, kind.orderingContext)
            } else {
                panel.collectionBehavior = Self.externalOverlayCollectionBehavior
                panel.hidesOnDeactivate = false
                panel.becomesKeyOnlyIfNeeded = false
                orderExternalOverlayHandler(panel, kind.orderingContext)
            }
        }

        afterOrder?()

        if resolvedMode == .modalKey,
           installDismissWatchersEnabled,
           currentSession?.publicSession.id == sessionID {
            dismissWatchers.install(
                for: panel,
                isStillCurrent: { [weak self] in
                    self?.currentSession?.publicSession.id == sessionID
                },
                dismiss: { [weak self] in
                    self?.handleOutsideInteraction(sessionID: sessionID)
                }
            )
        }

        return publicSession
    }

    /// Lock-guarded entry point called synchronously from `EventTapEngine`'s tap thread.
    ///
    /// Consumes bare `Tab` (accept) and bare `Esc` (dismiss) for an active `.ghostText` passive
    /// overlay without touching AppKit on the tap thread, and dismisses `.ghostText` on mouse down
    /// or non-accepting keystrokes while letting those events pass through to the host app.
    func handlePassiveOverlayEvent(_ event: EventTapEngine.PassiveOverlayKeyEvent) -> Bool {
        let targetSessionID: UUID? = passiveTapLock.withLock {
            guard passiveTapState.kind == .ghostText else { return nil }
            return passiveTapState.sessionID
        }
        guard let sessionID = targetSessionID else { return false }

        switch event {
        case .acceptTab:
            passiveTapLock.withLock {
                if passiveTapState.sessionID == sessionID {
                    passiveTapState = PassiveTapState()
                }
            }
            DispatchQueue.main.async { [weak self] in
                self?.completePassiveSession(sessionID: sessionID, accepted: true)
            }
            return true
        case .dismissEscape:
            passiveTapLock.withLock {
                if passiveTapState.sessionID == sessionID {
                    passiveTapState = PassiveTapState()
                }
            }
            DispatchQueue.main.async { [weak self] in
                self?.completePassiveSession(sessionID: sessionID, accepted: false)
            }
            return true
        case .dismissOtherKey, .dismissMouseDown:
            passiveTapLock.withLock {
                if passiveTapState.sessionID == sessionID {
                    passiveTapState = PassiveTapState()
                }
            }
            DispatchQueue.main.async { [weak self] in
                self?.completePassiveSession(sessionID: sessionID, accepted: false)
            }
            return false
        }
    }

    /// Triggers outside-interaction dismissal for the active overlay (respecting pinning).
    /// Used by the shared `PanelDismissWatchers` and panel test hooks.
    func triggerOutsideDismiss(for kind: OverlayKind? = nil) {
        guard let session = currentSession else { return }
        if let kind, session.publicSession.kind != kind { return }
        handleOutsideInteraction(sessionID: session.publicSession.id)
    }

    /// Dismisses the active overlay (or a specific session if `sessionID` is provided) without
    /// reactivating the source app. Safe to call repeatedly.
    @discardableResult
    func dismiss(
        sessionID: UUID? = nil,
        kind: OverlayKind? = nil,
        resumeMatching: Bool = true
    ) -> ActiveSession? {
        guard let session = currentSession else { return nil }
        if let sessionID, session.publicSession.id != sessionID { return nil }
        if let kind, session.publicSession.kind != kind { return nil }
        currentSession = nil
        teardownManagedSession(session, closePanel: true, resumeMatching: resumeMatching)
        return session.publicSession
    }

    /// Unified submit/cancel dismissal and focus-restoration entry point.
    ///
    /// Dismisses the active overlay first (releasing its matching suspension and external overlay
    /// hold), then restores focus to the captured external app using `SourceAppDelivery` and
    /// `SelectionReader.sourceFocusRetryDecision` with the 1000 ms Space-aware retry budget,
    /// 2-poll Accessibility settlement, and fail-closed timeout handling.
    func dismissAndRestoreFocus(
        sessionID: UUID? = nil,
        kind: OverlayKind? = nil,
        mode: FocusHandoffMode,
        sourceApp: NSRunningApplication? = nil,
        targetPID: pid_t? = nil,
        allowInitialThirdApp: Bool = false,
        maxPolls: Int = SelectionReader.sourceFocusMaxPolls,
        sourceAppActivator: ((NSRunningApplication) -> Void)? = nil,
        completion: ((FocusHandoffResult) -> Void)? = nil
    ) {
        let dismissed = dismiss(sessionID: sessionID, kind: kind, resumeMatching: true)

        if dismissed?.aboveWindow != nil {
            completion?(.restored)
            return
        }

        let resolvedApp = sourceApp ?? dismissed?.sourceApp
        let resolvedPID = targetPID ?? resolvedApp?.processIdentifier ?? dismissed?.armedFocusPID

        restoreFocus(
            to: resolvedApp,
            targetPID: resolvedPID,
            mode: mode,
            allowInitialThirdApp: allowInitialThirdApp,
            maxPolls: maxPolls,
            sourceAppActivator: sourceAppActivator,
            completion: completion
        )
    }

    /// Restores focus to an external source app using the unified `SourceAppDelivery` /
    /// `SelectionReader.sourceFocusRetryDecision` state machine (for example when cancelling a
    /// pending async open before a panel was presented, or cancelling an inline-search fill-in).
    func restoreFocus(
        to sourceApp: NSRunningApplication?,
        targetPID: pid_t? = nil,
        mode: FocusHandoffMode,
        allowInitialThirdApp: Bool = false,
        maxPolls: Int = SelectionReader.sourceFocusMaxPolls,
        sourceAppActivator: ((NSRunningApplication) -> Void)? = nil,
        completion: ((FocusHandoffResult) -> Void)? = nil
    ) {
        if let sourceAppActivator, let sourceApp {
            sourceAppActivator(sourceApp)
            completion?(.restored)
            return
        }

        let effectivePID = targetPID ?? sourceApp?.processIdentifier
        guard sourceApp != nil || (effectivePID ?? 0) > 0 else {
            completion?(.unavailable(.noSourceApp))
            return
        }

        focusRestorer(
            sourceApp,
            effectivePID,
            allowInitialThirdApp,
            maxPolls
        ) { result in
            if case .unavailable(let cause) = result {
                DevTypeLog.inject.info(
                    "[Overlay] focus handoff (\(mode == .submit ? "submit" : "cancel", privacy: .public)) refused: \(cause.reason, privacy: .public)"
                )
            }
            completion?(result)
        }
    }

    // MARK: - Internal lifecycle helpers

    private func handleOutsideInteraction(sessionID: UUID) {
        guard let session = currentSession, session.publicSession.id == sessionID else { return }
        if session.shouldIgnoreOutsideDismiss?() == true { return }
        if let onOutsideDismiss = session.onOutsideDismiss {
            onOutsideDismiss()
        } else {
            _ = dismiss(sessionID: sessionID)
        }
    }

    private func handlePanelWillClose(sessionID: UUID) {
        guard let session = currentSession, session.publicSession.id == sessionID else { return }
        currentSession = nil
        teardownManagedSession(session, closePanel: false)
        session.onWindowClosed?()
    }

    private func completePassiveSession(sessionID: UUID, accepted: Bool) {
        guard let session = currentSession, session.publicSession.id == sessionID else { return }
        currentSession = nil
        teardownManagedSession(session, closePanel: true)
        if accepted {
            session.onPassiveAccept?()
        } else {
            session.onPassiveDismiss?()
        }
    }

    private func teardownManagedSession(
        _ session: ManagedSession,
        closePanel: Bool,
        resumeMatching: Bool = true
    ) {
        passiveTapLock.withLock {
            if passiveTapState.sessionID == session.publicSession.id {
                passiveTapState = PassiveTapState()
            }
        }
        if let observer = session.windowCloseObserver {
            notificationCenter.removeObserver(observer)
        }
        dismissWatchers.removeAll()
        if closePanel {
            session.publicSession.panel.close()
        }
        if resumeMatching {
            session.matchingSuspension?.release()
        }
        if let holdID = session.overlayHoldID {
            activationCoordinator.releaseOverlayHold(
                holdID,
                reason: "\(session.publicSession.kind.suspensionReason).close"
            )
        }
    }

    private static func defaultFocusRestorer(
        sourceApp: NSRunningApplication?,
        targetPID: pid_t?,
        allowInitialThirdApp: Bool,
        maxPolls: Int,
        completion: @escaping (FocusHandoffResult) -> Void
    ) {
        let resolvedApp = sourceApp ?? targetPID.flatMap { NSRunningApplication(processIdentifier: $0) }
        SourceAppDelivery.perform(
            sourceApp: resolvedApp,
            allowInitialThirdApp: allowInitialThirdApp,
            maxPolls: maxPolls,
            onUnavailable: { cause in
                completion(.unavailable(cause))
            },
            operation: { _ in
                completion(.restored)
            }
        )
    }
}
