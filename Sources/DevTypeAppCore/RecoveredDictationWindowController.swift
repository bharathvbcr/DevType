import AppKit
import ExpanderEngine
import SwiftUI

/// Localized immutable copy used when a recovery window is created. `DateFormatter` otherwise
/// defaults to the system locale, which made a Japanese/Korean app session embed an English date
/// inside otherwise translated guidance.
struct RecoveredDictationPresentation: Equatable {
    let timestampText: String
    let guidance: String

    init(
        characterCount: Int,
        recordedAt: Date,
        localization: LocalizationManager = .shared
    ) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localization.effectiveLanguageCode())
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        timestampText = formatter.string(from: recordedAt)
        guidance = localization.s(
            "activity.recovery.guidance",
            max(0, characterCount),
            timestampText
        )
    }
}

/// Explicit review surface for a retained voice session (delivered or undelivered).
///
/// Activity history stores only an opaque session id and character count for undelivered sessions.
/// The dictated text is read from its protected session directory only after the user chooses
/// Review, and remains there until they explicitly delete it.
final class RecoveredDictationWindowController: NSWindowController {
    private static var controllers: [String: RecoveredDictationWindowController] = [:]

    static func show(referenceID: String, activityEventID: UUID? = nil) {
        if let existing = controllers[referenceID] {
            AppActivationPolicyCoordinator.shared.trackWindow(existing.window)
            WindowOrdering.makeKeyAndOrderFront(existing.window, context: "RecoveredDictation")
            NSApp.activate(ignoringOtherApps: true)
            existing.viewModel.requestInitialFocus()
            return
        }

        let capturedTargetApp = resolvePreviousExternalApp()

        guard let session = VoiceRecoveryService.shared
            .scanRecoverableSessions()
            .first(where: {
                $0.id.description == referenceID && !VoiceRecoveryService.recoveredText($0).isEmpty
            }) else {
            if let activityEventID {
                _ = ActivityHistoryStore.shared.remove(id: activityEventID)
            }
            DevTypeAlert.info(
                title: LocalizationManager.shared.s("activity.recovery.unavailable.title"),
                message: LocalizationManager.shared.s("activity.recovery.unavailable.message")
            )
            return
        }

        let controller = RecoveredDictationWindowController(
            session: session,
            activityEventID: activityEventID,
            targetApp: capturedTargetApp
        )
        controllers[referenceID] = controller
        AppActivationPolicyCoordinator.shared.trackWindow(controller.window)
        WindowOrdering.makeKeyAndOrderFront(controller.window, context: "RecoveredDictation")
        NSApp.activate(ignoringOtherApps: true)
        controller.viewModel.requestInitialFocus()
    }

    private let session: RecoverableVoiceSession
    private let activityEventID: UUID?
    private let text: String
    private let loc = LocalizationManager.shared
    let viewModel: RecoveredDictationViewModel
    let hostingController: NSHostingController<DevTypeEnvironmentRoot<RecoveredDictationView>>
    private let capturedTargetApp: NSRunningApplication?
    private let preflightEvaluator: () -> VoiceRecoveryInsertPreflight
    private let onInsertAction: (@MainActor (RecoverableVoiceSession, String) -> Void)?
    private let announcer: (String, NSAccessibilityPriorityLevel) -> Void
    private let discardHandler: (RecoverableVoiceSession) -> Bool
    private let removeActivityEventHandler: (UUID) -> Void

    /// Internal so the AppKit/SwiftUI contract can be exercised without scanning or mutating the
    /// real recovery directory. Production construction remains centralized in `show`.
    init(
        session: RecoverableVoiceSession,
        activityEventID: UUID? = nil,
        targetApp: NSRunningApplication? = nil,
        preflightEvaluator: @escaping () -> VoiceRecoveryInsertPreflight = {
            VoiceRecoveryInsertPreflight.evaluate()
        },
        onInsert: (@MainActor (RecoverableVoiceSession, String) -> Void)? = nil,
        announcer: @escaping (String, NSAccessibilityPriorityLevel) -> Void = { message, priority in
            DevTypeAccessibility.announce(message, priority: priority)
        },
        discardHandler: @escaping (RecoverableVoiceSession) -> Bool = {
            VoiceRecoveryService.shared.discard($0)
        },
        removeActivityEventHandler: @escaping (UUID) -> Void = {
            _ = ActivityHistoryStore.shared.remove(id: $0)
        }
    ) {
        self.session = session
        self.activityEventID = activityEventID
        self.capturedTargetApp = targetApp
        self.preflightEvaluator = preflightEvaluator
        self.onInsertAction = onInsert
        self.text = VoiceRecoveryService.recoveredText(session)
        self.announcer = announcer
        self.discardHandler = discardHandler
        self.removeActivityEventHandler = removeActivityEventHandler
        let presentation = RecoveredDictationPresentation(
            characterCount: text.count,
            recordedAt: session.snapshot.createdAt,
            localization: LocalizationManager.shared
        )
        let viewModel = RecoveredDictationViewModel(
            guidance: presentation.guidance,
            transcript: text,
            isDelivered: session.isDelivered
        )
        self.viewModel = viewModel

        let host = NSHostingController(
            rootView: DevTypeEnvironmentRoot {
                RecoveredDictationView(viewModel: viewModel)
            }
        )
        host.sizingOptions = []
        self.hostingController = host

        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 600, height: 460))
        window.minSize = NSSize(width: 520, height: 340)
        DevTypeTheme.styleWindow(window, title: LocalizationManager.shared.s("activity.recovery.title"))
        window.center()
        window.isReleasedWhenClosed = false

        super.init(window: window)
        viewModel.onCopy = { [weak self] in
            self?.copyTranscript()
        }
        viewModel.onInsert = { [weak self] in
            self?.insertIntoPreviousApp()
        }
        viewModel.onDelete = { [weak self] in
            self?.deleteTranscript()
        }
        viewModel.onClose = { [weak self] in
            self?.closeWindow()
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func copyTranscript() {
        if PasteboardBroker.shared.writeUserClipboardString(text) {
            let copied = loc.s("activity.recovery.copied")
            ToastPanel.show(copied, symbol: "doc.on.doc")
            DevTypeAccessibility.announce(copied, in: window)
        } else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.copyFailed.title"),
                message: loc.s("activity.recovery.copyFailed.message"),
                window: window
            )
        }
    }

    @objc private func insertIntoPreviousApp() {
        let preflight = preflightEvaluator()
        if let refusal = preflight.refusalMessage(localization: loc) {
            ToastPanel.show(refusal, symbol: "exclamationmark.triangle.fill", preempt: true)
            return
        }

        if let onInsertAction {
            close()
            onInsertAction(session, text)
            return
        }

        guard let targetApp = Self.resolvePreviousExternalApp(fallback: capturedTargetApp) else {
            ToastPanel.show(
                loc.s("activity.recovery.noPreviousApp"),
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
            return
        }

        let session = self.session
        let text = self.text
        let loc = self.loc
        close()

        if targetApp.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            targetApp.activate()
        }

        let lease = TargetLease(
            bundleIdentifier: targetApp.bundleIdentifier,
            processIdentifier: targetApp.processIdentifier
        )

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            VoiceInsertionService.shared.beginSession(targetLease: lease)
            let receipt = await VoiceInsertionService.shared.deliver(
                text: text,
                targetLease: lease,
                sessionID: session.id,
                generation: session.snapshot.generation
            )
            switch receipt.evidenceQuality {
            case .verifiedDirectAX, .settledUnverifiedPaste, .clipboardOnly:
                if !session.isDelivered {
                    do {
                        try VoiceSessionStore.shared.saveDeliveryReceipt(receipt, for: session.id)
                    } catch {
                        DevTypeLog.store.error(
                            "[Voice] could not persist recovery delivery receipt \(DevTypeLog.errorMetadata(error), privacy: .public)"
                        )
                    }
                    Self.removeActivityEvents(for: session.id)
                }
                ToastPanel.show(
                    loc.s("activity.recovery.inserted"),
                    symbol: "checkmark.circle.fill"
                )
            case .targetMismatch, .secureInputRefused, .permissionDenied, .timedOut, .cancelled, .failed:
                ToastPanel.show(
                    loc.s("voice.recovery.insertFailed"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
            }
        }
    }

    @objc private func deleteTranscript() {
        DevTypeAlert.confirm(
            title: loc.s("activity.recovery.delete.title"),
            message: loc.s("activity.recovery.delete.message"),
            confirmTitle: loc.s("common.delete"),
            cancelTitle: loc.s("common.cancel"),
            destructive: true,
            style: .warning,
            window: window
        ) { [weak self] in
            self?.performConfirmedDeletion()
        }
    }

    @discardableResult
    func performConfirmedDeletion() -> Bool {
        guard discardHandler(session) else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.deleteFailed.title"),
                message: loc.s("activity.recovery.deleteFailed.message"),
                window: window
            )
            return false
        }
        if let activityEventID {
            removeActivityEventHandler(activityEventID)
        } else {
            Self.removeActivityEvents(for: session.id)
        }
        announcer(loc.s("activity.recovery.announced.deleted"), .medium)
        close()
        return true
    }

    @objc private func closeWindow() { close() }

    @objc private func windowDidClose() {
        Self.controllers.removeValue(forKey: session.id.description)
    }

    private static func resolvePreviousExternalApp(
        fallback: NSRunningApplication? = nil
    ) -> NSRunningApplication? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ownPID,
           !frontmost.isTerminated {
            return frontmost
        }
        if let fallback, fallback.processIdentifier != ownPID, !fallback.isTerminated {
            return fallback
        }
        if let descriptor = LastExternalAppTracker.shared.lastExternalApp {
            return NSRunningApplication
                .runningApplications(withBundleIdentifier: descriptor.bundleIdentifier)
                .first(where: { !$0.isTerminated && $0.processIdentifier != ownPID })
        }
        return nil
    }

    private static func removeActivityEvents(for sessionID: VoiceSessionID) {
        let reference = sessionID.description
        for event in ActivityHistoryStore.shared.recentEvents() where event.referenceID == reference {
            _ = ActivityHistoryStore.shared.remove(id: event.id)
        }
    }
}
