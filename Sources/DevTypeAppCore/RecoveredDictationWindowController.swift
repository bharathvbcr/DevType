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

/// Explicit review surface for a retained, undelivered voice session.
///
/// Activity history stores only an opaque session id and character count. The dictated text is
/// read from its protected session directory only after the user chooses Review, and remains
/// there until they explicitly delete it.
final class RecoveredDictationWindowController: NSWindowController {
    private static var controllers: [String: RecoveredDictationWindowController] = [:]

    static func show(referenceID: String, activityEventID: UUID) {
        if let existing = controllers[referenceID] {
            AppActivationPolicyCoordinator.shared.trackWindow(existing.window)
            WindowOrdering.makeKeyAndOrderFront(existing.window, context: "RecoveredDictation")
            NSApp.activate(ignoringOtherApps: true)
            existing.viewModel.requestInitialFocus()
            return
        }

        guard let session = VoiceRecoveryService.shared
            .recoverableUndelivered()
            .first(where: { $0.id.description == referenceID }) else {
            _ = ActivityHistoryStore.shared.remove(id: activityEventID)
            DevTypeAlert.info(
                title: LocalizationManager.shared.s("activity.recovery.unavailable.title"),
                message: LocalizationManager.shared.s("activity.recovery.unavailable.message")
            )
            return
        }

        let controller = RecoveredDictationWindowController(
            session: session,
            activityEventID: activityEventID
        )
        controllers[referenceID] = controller
        AppActivationPolicyCoordinator.shared.trackWindow(controller.window)
        WindowOrdering.makeKeyAndOrderFront(controller.window, context: "RecoveredDictation")
        NSApp.activate(ignoringOtherApps: true)
        controller.viewModel.requestInitialFocus()
    }

    private let session: RecoverableVoiceSession
    private let activityEventID: UUID
    private let text: String
    private let loc = LocalizationManager.shared
    let viewModel: RecoveredDictationViewModel
    let hostingController: NSHostingController<DevTypeEnvironmentRoot<RecoveredDictationView>>

    /// Internal so the AppKit/SwiftUI contract can be exercised without scanning or mutating the
    /// real recovery directory. Production construction remains centralized in `show`.
    init(session: RecoverableVoiceSession, activityEventID: UUID) {
        self.session = session
        self.activityEventID = activityEventID
        self.text = VoiceRecoveryService.recoveredText(session)
        let presentation = RecoveredDictationPresentation(
            characterCount: text.count,
            recordedAt: session.snapshot.createdAt,
            localization: LocalizationManager.shared
        )
        let viewModel = RecoveredDictationViewModel(
            guidance: presentation.guidance,
            transcript: text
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
        window.minSize = NSSize(width: 460, height: 340)
        DevTypeTheme.styleWindow(window, title: LocalizationManager.shared.s("activity.recovery.title"))
        window.center()
        window.isReleasedWhenClosed = false

        super.init(window: window)

        viewModel.onCopy = { [weak self] in
            self?.copyTranscript()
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
            guard let self else { return }
            guard VoiceRecoveryService.shared.discard(self.session) else {
                DevTypeAlert.warn(
                    title: self.loc.s("activity.recovery.deleteFailed.title"),
                    message: self.loc.s("activity.recovery.deleteFailed.message"),
                    window: self.window
                )
                return
            }
            _ = ActivityHistoryStore.shared.remove(id: self.activityEventID)
            self.close()
        }
    }

    @objc private func closeWindow() { close() }

    @objc private func windowDidClose() {
        Self.controllers.removeValue(forKey: session.id.description)
    }
}
