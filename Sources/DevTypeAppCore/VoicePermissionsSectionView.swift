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

        init(kind: PermissionKind, symbol: String) {
            self.kind = kind
            request = CapsuleButton(title: "", symbol: "hand.raised", style: .primary, target: nil, action: nil)
            settings = CapsuleButton(title: "", symbol: "gearshape", style: .secondary, target: nil, action: nil)
            view = PermissionRowView(symbol: symbol, title: "", description: "", buttons: [settings, request])
        }
    }

    var onOpenSettings: ((PermissionKind) -> Void)?
    /// Called once macOS has answered a request, with text for VoiceOver.
    var onRequestFinished: ((String) -> Void)?

    private let statusProvider: () -> VoicePermissionStatus
    private let requestHandler: RequestHandler
    private let context: (() -> EngineContext)?
    private let loc = LocalizationManager.shared
    private let titleLabel = AutoWrappingLabel()
    private let hintLabel = AutoWrappingLabel()
    private let microphone = Row(kind: .microphone, symbol: "mic.fill")
    private let speech = Row(kind: .speechRecognition, symbol: "waveform")
    private var pendingRequest: PermissionKind?

    init(
        statusProvider: @escaping () -> VoicePermissionStatus,
        requestHandler: @escaping RequestHandler,
        showsHeader: Bool = true,
        context: (() -> EngineContext)? = nil
    ) {
        self.statusProvider = statusProvider
        self.requestHandler = requestHandler
        self.context = context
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

        let header: [(view: NSView, spacing: CGFloat)] = showsHeader ? [(titleLabel, 0), (hintLabel, 2)] : []
        let gaps = header + [(microphone.view, showsHeader ? 12 : 0), (speech.view, 14)]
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
        refresh()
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
        refresh()
        DevTypeLog.permission.info(
            "[Permission] UI voice request kind=\(DevTypeLog.kindName(row.kind), privacy: .public)"
        )
        Task { @MainActor [weak self, requestHandler] in
            await requestHandler(row.kind)
            guard let self else { return }
            self.pendingRequest = nil
            self.refresh()
            let name = PermissionCopy.localized(using: self.loc).settingsToggleDisplayName(for: row.kind)
            self.onRequestFinished?("\(name): \(row.view.statusLabel.stringValue)")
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
