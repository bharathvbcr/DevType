import AppKit
import ExpanderEngine

/// Live state of the two permissions that only voice dictation uses.
struct VoicePermissionStatus: Equatable {
    enum Access: String, CaseIterable {
        case authorized
        /// macOS has not asked yet. This is the only state in which a request shows a prompt.
        case notDetermined
        /// macOS will not ask again; only System Settings can change it.
        case denied
        /// Device management or parental controls decide. The user cannot change it here.
        case restricted
    }

    var microphone: Access
    var speechRecognition: Access

    static func live() -> Self {
        Self(
            microphone: Access(DurableVoiceCapture.microphonePermissionStatus()),
            speechRecognition: Access(SpeechAuthorization.status())
        )
    }

    var microphoneStatus: DurableVoiceCapture.MicrophonePermissionStatus {
        switch microphone {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        }
    }

    var speechStatus: SpeechAuthorization.Status {
        switch speechRecognition {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        }
    }

    /// Changes whenever either permission does, for live-refresh fingerprints.
    var signature: String { "\(microphone.rawValue)/\(speechRecognition.rawValue)" }
}

extension VoicePermissionStatus.Access {
    init(_ status: DurableVoiceCapture.MicrophonePermissionStatus) {
        switch status {
        case .authorized: self = .authorized
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        case .restricted: self = .restricted
        }
    }

    init(_ status: SpeechAuthorization.Status) {
        switch status {
        case .authorized: self = .authorized
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        case .restricted: self = .restricted
        }
    }
}

/// Microphone and Speech Recognition, shown in Setup, Permission Recovery and Voice preferences.
///
/// Both are optional: nothing here gates Finish or the engine status. Each row offers the one
/// action that can work in its state, because asking again after a denial shows no prompt.
final class VoicePermissionsSectionView: NSView {
    typealias RequestHandler = (PermissionKind) async -> Void

    /// The engine in use, for a surface where it is known. Whether Speech Recognition is needed
    /// at all depends on it.
    struct EngineContext: Equatable {
        var engine: TranscriptionEngine
        var liveRecognitionRequested: Bool
    }

    static let liveRequest: RequestHandler = { kind in
        _ = await PermissionRequester.shared.request(kind: kind)
    }

    private final class Row {
        let kind: PermissionKind
        let request: CapsuleButton
        let settings: CapsuleButton
        let view: PermissionRowView

        init(kind: PermissionKind, symbol: String, requestStyle: CapsuleButton.Style) {
            self.kind = kind
            request = CapsuleButton(title: "", symbol: "hand.raised", style: requestStyle, target: nil, action: nil)
            settings = CapsuleButton(title: "", symbol: "gearshape", style: .secondary, target: nil, action: nil)
            view = PermissionRowView(symbol: symbol, title: "", description: "", buttons: [settings, request])
        }
    }

    var onOpenSettings: ((PermissionKind) -> Void)?
    /// Called once macOS has answered a request, with text for VoiceOver.
    var onRequestFinished: ((String) -> Void)?
    /// Called with "name: status" when a permission changed without a request from this section,
    /// for example in System Settings. Only for a section on screen, and only while DevType is
    /// active, because VoiceOver is speaking for another app until then.
    var onStatusChanged: (String) -> Void = { DevTypeAccessibility.announce($0) }

    private let statusProvider: () -> VoicePermissionStatus
    private let requestHandler: RequestHandler
    private let context: (() -> EngineContext)?
    private let loc = LocalizationManager.shared
    private let titleLabel = AutoWrappingLabel()
    private let hintLabel = AutoWrappingLabel()
    private let microphone: Row
    private let speech: Row
    private let isAppActive: () -> Bool
    private let notificationCenter: NotificationCenter
    private var activationObserver: NSObjectProtocol?
    private var pendingRequest: PermissionKind?
    /// Where focus waits while macOS answers the request it came from.
    private var parkedFocus: ParkedFocus?
    /// The state the user has already been told about, or could read when the section appeared.
    private var knownStatus: VoicePermissionStatus?

    init(
        statusProvider: @escaping () -> VoicePermissionStatus,
        requestHandler: @escaping RequestHandler,
        showsHeader: Bool = true,
        emphasizesRequests: Bool = true,
        isAppActive: @escaping () -> Bool = { NSApplication.shared.isActive },
        notificationCenter: NotificationCenter = .default,
        context: (() -> EngineContext)? = nil
    ) {
        self.statusProvider = statusProvider
        self.requestHandler = requestHandler
        self.isAppActive = isAppActive
        self.notificationCenter = notificationCenter
        self.context = context
        // Voice is optional. Where a required permission may be missing on the same screen, that
        // one gets the strong button instead.
        let requestStyle: CapsuleButton.Style = emphasizesRequests ? .primary : .secondary
        microphone = Row(kind: .microphone, symbol: "mic.fill", requestStyle: requestStyle)
        speech = Row(kind: .speechRecognition, symbol: "waveform", requestStyle: requestStyle)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.dtBindFont(style: .callout, weight: .semibold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        hintLabel.dtBindFont(style: .caption2)
        hintLabel.textColor = DevTypeTheme.textSecondary

        microphone.request.target = self
        microphone.request.action = #selector(requestMicrophone)
        microphone.settings.target = self
        microphone.settings.action = #selector(openMicrophoneSettings)
        speech.request.target = self
        speech.request.action = #selector(requestSpeech)
        speech.settings.target = self
        speech.settings.action = #selector(openSpeechSettings)

        var gaps: [(view: NSView, spacing: CGFloat)] = showsHeader ? [(titleLabel, 0), (hintLabel, 2)] : []
        gaps.append((microphone.view, showsHeader ? 12 : 0))
        gaps.append((speech.view, 14))
        var previousBottom = topAnchor
        for (view, spacing) in gaps {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: previousBottom, constant: spacing),
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor)
            ])
            previousBottom = view.bottomAnchor
        }
        previousBottom.constraint(equalTo: bottomAnchor).isActive = true
        activationObserver = notificationCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.isVisible == true else { return }
                self.refresh()
            }
        }
        refresh()
    }

    deinit {
        if let activationObserver {
            notificationCenter.removeObserver(activationObserver)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Re-reads both permissions and re-renders in the current language.
    func refresh() {
        titleLabel.stringValue = loc.s("permission.voice.title")
        hintLabel.stringValue = loc.s("permission.voice.hint")
        let status = statusProvider()
        render(microphone, access: status.microphone)
        render(speech, access: status.speechRecognition)
        announceChanges(in: status)
    }

    // MARK: - Changes made elsewhere

    private func announceChanges(in status: VoicePermissionStatus) {
        guard let known = knownStatus, window?.isVisible == true, !isHiddenOrHasHiddenAncestor else {
            knownStatus = status
            return
        }
        // Both waits end in another refresh: the answer to the request, or activation.
        guard pendingRequest == nil, isAppActive(), known != status else { return }
        knownStatus = status
        var changes: [String] = []
        if known.microphone != status.microphone { changes.append(announcement(for: microphone)) }
        if known.speechRecognition != status.speechRecognition { changes.append(announcement(for: speech)) }
        onStatusChanged(changes.joined(separator: ". "))
    }

    private func announcement(for row: Row) -> String {
        let name = PermissionCopy.localized(using: loc).settingsToggleDisplayName(for: row.kind)
        return "\(name): \(row.view.statusLabel.stringValue)"
    }

    /// `onRequestFinished` reports this one.
    private func markKnown(_ kind: PermissionKind) {
        let status = statusProvider()
        if kind == .microphone {
            knownStatus?.microphone = status.microphone
        } else {
            knownStatus?.speechRecognition = status.speechRecognition
        }
    }

    private func render(_ row: Row, access: VoicePermissionStatus.Access) {
        let copy = PermissionCopy.localized(using: loc)
        let use = use(of: row.kind)
        var description = use.description ?? copy.unlockDescription(for: row.kind)
        if access == .restricted {
            description += " " + loc.s("permission.voice.restricted")
        }
        row.view.setCopy(title: copy.settingsToggleDisplayName(for: row.kind), description: description)
        row.request.title = loc.s("recovery.request")
        row.settings.title = copy.openSettingsButtonTitle(for: row.kind)
        row.request.isHidden = access != .notDetermined || !use.isUsed
        row.request.isEnabled = pendingRequest == nil
        row.settings.isHidden = access != .denied || !use.isUsed
        row.view.setStatus(statusText(for: access), color: Self.color(for: access))
        row.view.buttonsDidChange()
    }

    /// What the current engine does with a permission. Asking for one it never uses would only
    /// add a prompt, so such a row keeps its status and loses its buttons.
    private func use(of kind: PermissionKind) -> (description: String?, isUsed: Bool) {
        guard kind == .speechRecognition, let context = context?() else { return (nil, true) }
        let engine = loc.s(context.engine.localizationKey)
        if context.engine.usesAppleSpeechForFinalTranscript {
            return (loc.s("permission.voice.speech.required", engine), true)
        }
        return context.liveRecognitionRequested
            ? (loc.s("permission.voice.speech.previewOnly", engine), true)
            : (loc.s("permission.voice.speech.unused", engine), false)
    }

    private func statusText(for access: VoicePermissionStatus.Access) -> String {
        switch access {
        case .authorized: return loc.s("recovery.status.granted")
        case .notDetermined: return loc.s("status.notRequested")
        case .denied: return loc.s("status.denied")
        case .restricted: return loc.s("status.restricted")
        }
    }

    private static func color(for access: VoicePermissionStatus.Access) -> NSColor {
        switch access {
        case .authorized: return DevTypeTheme.statusGreen
        case .notDetermined: return DevTypeTheme.textSecondary
        case .denied, .restricted: return DevTypeTheme.statusOrange
        }
    }

    // MARK: - Actions

    @objc private func requestMicrophone() { request(microphone) }
    @objc private func requestSpeech() { request(speech) }
    @objc private func openMicrophoneSettings() { onOpenSettings?(.microphone) }
    @objc private func openSpeechSettings() { onOpenSettings?(.speechRecognition) }

    /// One prompt at a time: macOS answers whenever the user does, which can be minutes later.
    private func request(_ row: Row) {
        guard pendingRequest == nil else { return }
        pendingRequest = row.kind
        // Read before the refresh: a disabled button leaves the key-view loop.
        let following = viewsFollowingIfFocused(row.request)
        refresh()
        if let following {
            parkFocus(from: row.request, following: following)
        }
        DevTypeLog.permission.info(
            "[Permission] UI voice request kind=\(DevTypeLog.kindName(row.kind), privacy: .public)"
        )
        Task { @MainActor [weak self, requestHandler] in
            await requestHandler(row.kind)
            guard let self else { return }
            self.pendingRequest = nil
            self.markKnown(row.kind)
            self.refresh()
            self.returnFocus(to: row)
            self.onRequestFinished?(self.announcement(for: row))
        }
    }

    // MARK: - Focus

    /// The rest of the Tab order after `button`, or nil when it does not have the focus.
    private func viewsFollowingIfFocused(_ button: NSView) -> [NSView]? {
        guard let window, window.firstResponder === button else { return nil }
        var views: [NSView] = []
        var next = button.nextKeyView
        while let view = next, view !== button, views.count < 256, !views.contains(where: { $0 === view }) {
            views.append(view)
            next = view.nextKeyView
        }
        return views
    }

    /// Both Request buttons are off until macOS answers. Focus waits on the nearest other control
    /// rather than on the window's preferred one: in Setup that is Finish, where the next press of
    /// Space would close the window.
    private func parkFocus(from button: NSView, following: [NSView]) {
        guard let window, window.attachedSheet == nil else { return }
        guard let standIn = following.first(where: { ParkedFocus.canWait(on: $0, in: window) }),
              window.makeFirstResponder(standIn) else { return }
        parkedFocus = ParkedFocus(origin: button, standIn: standIn, following: following, in: window)
    }

    /// Back to the row that asked, or to the next thing this section still offers. With nothing
    /// left to do here, focus stays where it waited.
    private func returnFocus(to row: Row) {
        defer { parkedFocus = nil }
        guard let window, let parkedFocus, parkedFocus.isUnmoved, window.attachedSheet == nil else { return }
        let other = row === microphone ? speech : microphone
        let destination = [row.request, row.settings, other.request, other.settings].first {
            KeyViewLoopCoordinator.isEligible($0)
        }
        if let destination {
            window.makeFirstResponder(destination)
        }
    }

    // MARK: - Testing

    func rowForTesting(_ kind: PermissionKind) -> PermissionRowView? {
        [microphone, speech].first { $0.kind == kind }?.view
    }

    func requestButtonForTesting(_ kind: PermissionKind) -> CapsuleButton? {
        [microphone, speech].first { $0.kind == kind }?.request
    }

    func settingsButtonForTesting(_ kind: PermissionKind) -> CapsuleButton? {
        [microphone, speech].first { $0.kind == kind }?.settings
    }
}
