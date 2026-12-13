import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

/// Pure formatting and localized copy helpers for the single-file transcription window.
/// Kept separate from AppKit views so every state and error message is unit-testable.
enum TranscribeFilePresentation {
    /// Formats a recording duration as `MM:SS` (or `H:MM:SS` for recordings an hour or longer).
    static func formattedDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let totalSeconds = Int(seconds.rounded())
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// Builds the header subtitle (`voice-memo-standup.m4a · 04:18`), or just the filename
    /// while file metadata is still being inspected.
    static func subtitle(
        fileName: String,
        durationSeconds: Double?,
        localization: LocalizationManager = .shared
    ) -> String {
        guard let durationSeconds else { return fileName }
        return localization.s(
            "voice.file.subtitle.format",
            fileName,
            formattedDuration(durationSeconds)
        )
    }

    /// Builds the primary insertion button title (`Insert into Slack` or `Insert into Previous App`).
    static func insertButtonTitle(
        targetAppName: String?,
        localization: LocalizationManager = .shared
    ) -> String {
        if let name = targetAppName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return localization.s("voice.file.action.insertIntoApp", name)
        }
        return localization.s("voice.file.action.insertPrevious")
    }

    /// Maps a `FileTranscriptionError` into a clear, actionable localized recovery message.
    static func errorMessage(
        for error: Error,
        localization: LocalizationManager = .shared
    ) -> String {
        guard let fileError = error as? FileTranscriptionError else {
            return error.localizedDescription
        }
        switch fileError {
        case .unreadableAudioFile(let fileName):
            return localization.s("voice.file.error.unreadable", fileName)
        case .emptyAudioFile(let fileName):
            return localization.s("voice.file.error.emptyFile", fileName)
        case .cloudConsentRequired(let providerDisplayName):
            return localization.s("voice.file.error.cloudConsent", providerDisplayName)
        case .payloadTooLarge(let providerDisplayName, let limitDescription):
            if limitDescription.isEmpty {
                return localization.s(
                    "voice.file.error.payloadTooLarge.generic",
                    providerDisplayName
                )
            }
            return localization.s(
                "voice.file.error.payloadTooLarge",
                limitDescription,
                providerDisplayName
            )
        case .noReadyProvider(let failure):
            return VoiceDictationController.message(for: failure, localization: localization)
        case .providerFailure(let failure):
            return VoiceDictationController.message(for: failure, localization: localization)
        case .emptyTranscript:
            return localization.s("voice.file.error.emptyTranscript")
        case .cancelled:
            return localization.s("voice.file.status.cancelled")
        }
    }

    /// Audio `UTType`s readable by `AVAudioFile` (M4A, MP3, WAV, CAF, AIFF, FLAC).
    static var supportedAudioContentTypes: [UTType] {
        let candidates: [UTType?] = [
            .mpeg4Audio,
            UTType(filenameExtension: "m4a"),
            .mp3,
            .wav,
            UTType(filenameExtension: "caf"),
            .aiff,
            UTType(filenameExtension: "aif"),
            UTType(filenameExtension: "flac")
        ]
        var seen: Set<String> = []
        var result: [UTType] = []
        for type in candidates.compactMap({ $0 }) {
            if seen.insert(type.identifier).inserted {
                result.append(type)
            }
        }
        return result
    }
}

/// Centered Crimson Glass utility window for transcribing a single local audio file.
/// Modeled on `RecoveredDictationWindowController` and the approved Stitch mockup.
@MainActor
final class TranscribeFileWindowController: NSWindowController {
    enum State: Equatable {
        case idle
        case transcribing(fileName: String, durationSeconds: Double?, providerName: String)
        case completed(
            fileName: String,
            durationSeconds: Double,
            providerName: String,
            transcript: String
        )
        case failed(
            fileName: String,
            durationSeconds: Double?,
            providerName: String,
            message: String
        )
        case cancelled(fileName: String, providerName: String)
    }

    private let service: FileTranscriptionService
    private let configurationProvider: () -> FileTranscriptionConfiguration
    private let onInsertTranscript: (String, NSRunningApplication?) -> Void
    private let onOpenVoicePreferences: () -> Void
    private let pickAudioFile: (NSWindow?, @escaping (URL?) -> Void) -> Void
    private let loc = LocalizationManager.shared

    private(set) var state: State = .idle
    private var sourceApp: NSRunningApplication?
    private var activeFileURL: URL?
    private var activeSessionID: VoiceSessionID?
    private var activeTask: Task<Void, Never>?
    private var copyFeedbackWorkItem: DispatchWorkItem?

    // UI elements
    private let subtitleLabel: NSTextField
    private let providerBadge: PillBadgeView
    private let progressRow: NSStackView
    private let progressSpinner: NSProgressIndicator
    private let progressStatusLabel: NSTextField
    private let errorBanner: ThemedSurfaceView
    private let errorMessageLabel: NSTextField
    private let openPrefsButton: CapsuleButton
    private let transcriptTextView: NSTextView
    private let leftActionButton: CapsuleButton
    private let saveButton: CapsuleButton
    private let copyButton: CapsuleButton
    private let insertButton: CapsuleButton

    init(
        sourceApp: NSRunningApplication? = nil,
        service: FileTranscriptionService = .shared,
        configurationProvider: @escaping () -> FileTranscriptionConfiguration = {
            FileTranscriptionConfiguration.current()
        },
        onInsertTranscript: @escaping (String, NSRunningApplication?) -> Void,
        onOpenVoicePreferences: @escaping () -> Void,
        pickAudioFile: ((NSWindow?, @escaping (URL?) -> Void) -> Void)? = nil
    ) {
        self.sourceApp = sourceApp
        self.service = service
        self.configurationProvider = configurationProvider
        self.onInsertTranscript = onInsertTranscript
        self.onOpenVoicePreferences = onOpenVoicePreferences
        self.pickAudioFile = pickAudioFile ?? Self.defaultAudioFilePicker

        let loc = LocalizationManager.shared
        let initialConfig = configurationProvider()

        let controller = NSViewController()
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        // MARK: Header bar
        let headerContainer = NSView()
        headerContainer.translatesAutoresizingMaskIntoConstraints = false

        let badgeBackground = ThemedSurfaceView(
            background: { DevTypeTheme.accent.withAlphaComponent(0.88) },
            border: { DevTypeTheme.accentBright.withAlphaComponent(0.45) },
            borderWidth: 1,
            cornerRadius: 8,
            masksToBounds: true
        )
        badgeBackground.translatesAutoresizingMaskIntoConstraints = false
        let badgeIcon = NSImageView()
        badgeIcon.translatesAutoresizingMaskIntoConstraints = false
        badgeIcon.image = DevTypeTheme.tintedSymbol(
            "waveform",
            size: 16,
            weight: .semibold,
            color: .white
        )
        badgeBackground.addSubview(badgeIcon)

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("voice.file.title"),
            style: .title3,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        let subtitle = DevTypeTheme.makeLabel(
            loc.s("voice.file.status.empty"),
            style: .caption1,
            weight: .regular,
            color: DevTypeTheme.textSecondary
        )
        subtitle.lineBreakMode = .byTruncatingMiddle
        self.subtitleLabel = subtitle

        let titleStack = NSStackView(views: [titleLabel, subtitle])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        titleStack.translatesAutoresizingMaskIntoConstraints = false

        let badge = PillBadgeView(
            text: initialConfig.preferredProviderDisplayName,
            tint: DevTypeTheme.statusBlue,
            showsDot: true,
            truncates: true
        )
        badge.maximumWidth = 220
        self.providerBadge = badge

        headerContainer.addSubview(badgeBackground)
        headerContainer.addSubview(titleStack)
        headerContainer.addSubview(badge)

        let headerDivider = DevTypeTheme.makeDivider(axis: .horizontal)
        headerDivider.translatesAutoresizingMaskIntoConstraints = false

        // MARK: Progress indicator row
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        self.progressSpinner = spinner

        let statusLabel = DevTypeTheme.makeLabel(
            loc.s("voice.file.status.preparing"),
            style: .caption1,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )
        self.progressStatusLabel = statusLabel

        let progressStack = NSStackView(views: [spinner, statusLabel])
        progressStack.orientation = .horizontal
        progressStack.alignment = .centerY
        progressStack.spacing = 8
        progressStack.translatesAutoresizingMaskIntoConstraints = false
        progressStack.isHidden = true
        self.progressRow = progressStack

        // MARK: Inline error banner
        let errBanner = ThemedSurfaceView(
            background: { DevTypeTheme.accent.withAlphaComponent(0.14) },
            border: { DevTypeTheme.accentBright.withAlphaComponent(0.42) },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control,
            masksToBounds: true,
            observesDisplayOptions: true
        )
        errBanner.translatesAutoresizingMaskIntoConstraints = false
        errBanner.isHidden = true
        self.errorBanner = errBanner

        let errIcon = NSImageView()
        errIcon.translatesAutoresizingMaskIntoConstraints = false
        errIcon.image = DevTypeTheme.tintedSymbol(
            "exclamationmark.triangle.fill",
            size: 15,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )

        let errLabel = DevTypeTheme.makeLabel(
            "",
            style: .callout,
            weight: .regular,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        errLabel.translatesAutoresizingMaskIntoConstraints = false
        self.errorMessageLabel = errLabel

        let prefsButton = CapsuleButton(
            title: loc.s("voice.file.action.openVoicePrefs"),
            symbol: "slider.horizontal.3",
            style: .secondary,
            target: nil,
            action: nil
        )
        prefsButton.translatesAutoresizingMaskIntoConstraints = false
        self.openPrefsButton = prefsButton

        errBanner.addSubview(errIcon)
        errBanner.addSubview(errLabel)
        errBanner.addSubview(prefsButton)

        // MARK: Recessed scrollable transcript card
        let transcriptCard = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control,
            masksToBounds: true,
            observesDisplayOptions: true
        )
        transcriptCard.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView()
        textView.string = ""
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.dtBindFont(style: .body)
        textView.textColor = DevTypeTheme.textPrimary
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: 600,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(loc.s("voice.file.transcript.ax"))
        self.transcriptTextView = textView

        let scroll = ThemedScrollView(
            border: nil,
            borderWidth: 0,
            cornerRadius: DevTypeTheme.Radius.control,
            observesDisplayOptions: true
        )
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.documentView = textView
        transcriptCard.addSubview(scroll)

        // MARK: Footer bar
        let footerDivider = DevTypeTheme.makeDivider(axis: .horizontal)
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        let leftBtn = CapsuleButton(
            title: loc.s("voice.file.action.transcribeAnother"),
            style: .secondary,
            target: nil,
            action: nil
        )
        leftBtn.translatesAutoresizingMaskIntoConstraints = false
        self.leftActionButton = leftBtn

        let saveBtn = CapsuleButton(
            title: loc.s("voice.file.action.saveTxt"),
            style: .secondary,
            target: nil,
            action: nil
        )
        saveBtn.translatesAutoresizingMaskIntoConstraints = false
        self.saveButton = saveBtn

        let copyBtn = CapsuleButton(
            title: loc.s("voice.file.action.copy"),
            style: .secondary,
            target: nil,
            action: nil
        )
        copyBtn.translatesAutoresizingMaskIntoConstraints = false
        self.copyButton = copyBtn

        let insertBtn = CapsuleButton(
            title: TranscribeFilePresentation.insertButtonTitle(
                targetAppName: sourceApp?.localizedName,
                localization: loc
            ),
            style: .primary,
            target: nil,
            action: nil
        )
        insertBtn.translatesAutoresizingMaskIntoConstraints = false
        self.insertButton = insertBtn

        let rightButtons = NSStackView(views: [saveBtn, copyBtn, insertBtn])
        rightButtons.orientation = .horizontal
        rightButtons.spacing = 8
        rightButtons.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [progressStack, errBanner, transcriptCard])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerContainer)
        root.addSubview(headerDivider)
        root.addSubview(contentStack)
        root.addSubview(footerDivider)
        root.addSubview(leftBtn)
        root.addSubview(rightButtons)

        NSLayoutConstraint.activate([
            // Header
            headerContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            headerContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            headerContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            badgeBackground.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
            badgeBackground.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),
            badgeBackground.widthAnchor.constraint(equalToConstant: 32),
            badgeBackground.heightAnchor.constraint(equalToConstant: 32),

            badgeIcon.centerXAnchor.constraint(equalTo: badgeBackground.centerXAnchor),
            badgeIcon.centerYAnchor.constraint(equalTo: badgeBackground.centerYAnchor),

            titleStack.leadingAnchor.constraint(equalTo: badgeBackground.trailingAnchor, constant: 10),
            titleStack.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 2),
            titleStack.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -2),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -12),

            badge.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
            badge.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),

            headerDivider.topAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: 12),
            headerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            // Content stack
            contentStack.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 14),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            contentStack.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -14),

            errBanner.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            transcriptCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor),

            // Error banner layout
            errIcon.leadingAnchor.constraint(equalTo: errBanner.leadingAnchor, constant: 12),
            errIcon.topAnchor.constraint(equalTo: errBanner.topAnchor, constant: 12),
            errIcon.widthAnchor.constraint(equalToConstant: 16),
            errIcon.heightAnchor.constraint(equalToConstant: 16),

            errLabel.leadingAnchor.constraint(equalTo: errIcon.trailingAnchor, constant: 10),
            errLabel.topAnchor.constraint(equalTo: errBanner.topAnchor, constant: 10),
            errLabel.trailingAnchor.constraint(equalTo: errBanner.trailingAnchor, constant: -12),

            prefsButton.topAnchor.constraint(equalTo: errLabel.bottomAnchor, constant: 8),
            prefsButton.leadingAnchor.constraint(equalTo: errLabel.leadingAnchor),
            prefsButton.bottomAnchor.constraint(equalTo: errBanner.bottomAnchor, constant: -10),

            // Transcript card scroll view
            scroll.topAnchor.constraint(equalTo: transcriptCard.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: transcriptCard.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: transcriptCard.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: transcriptCard.bottomAnchor),

            // Footer
            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: rightButtons.topAnchor, constant: -12),

            leftBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            leftBtn.centerYAnchor.constraint(equalTo: rightButtons.centerYAnchor),

            rightButtons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            rightButtons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        controller.view = root

        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(NSSize(width: 680, height: 540))
        window.minSize = NSSize(width: 520, height: 380)
        DevTypeTheme.styleWindow(window, title: loc.s("voice.file.title"))
        window.center()
        window.isReleasedWhenClosed = false

        super.init(window: window)

        prefsButton.target = self
        prefsButton.action = #selector(openVoicePreferencesAction)
        leftBtn.target = self
        leftBtn.action = #selector(leftActionClicked)
        saveBtn.target = self
        saveBtn.action = #selector(saveTranscriptAction)
        copyBtn.target = self
        copyBtn.action = #selector(copyTranscriptAction)
        insertBtn.target = self
        insertBtn.action = #selector(insertTranscriptAction)
        insertBtn.keyEquivalent = "\r"

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose),
            name: NSWindow.willCloseNotification,
            object: window
        )

        applyState(.idle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Updates the target app used for "Insert into <App>" when re-triggered from another app.
    func updateSourceApp(_ app: NSRunningApplication?) {
        sourceApp = app
        insertButton.title = TranscribeFilePresentation.insertButtonTitle(
            targetAppName: app?.localizedName,
            localization: loc
        )
    }

    /// Opens the audio file picker and starts transcribing the chosen file.
    func presentPickerAndTranscribe(sourceApp: NSRunningApplication?) {
        updateSourceApp(sourceApp)
        pickAudioFile(window?.isVisible == true ? window : nil) { [weak self] url in
            guard let self, let url else { return }
            self.showWindowAndTranscribe(fileURL: url)
        }
    }

    /// Brings the sheet forward and transcribes `fileURL`.
    func showWindowAndTranscribe(fileURL: URL) {
        WindowOrdering.makeKeyAndOrderFront(window, context: "TranscribeAudioFile")
        NSApp.activate(ignoringOtherApps: true)
        startTranscription(fileURL: fileURL)
    }

    /// Starts transcribing `fileURL`, cancelling any previous in-flight session first.
    func startTranscription(fileURL: URL) {
        cancelActiveTaskOnly()
        activeFileURL = fileURL
        let sessionID = VoiceSessionID()
        activeSessionID = sessionID

        let configuration = configurationProvider()
        let fileName = fileURL.lastPathComponent
        let initialProviderName = configuration.preferredProviderDisplayName

        transcriptTextView.string = ""
        applyState(.transcribing(
            fileName: fileName,
            durationSeconds: nil,
            providerName: initialProviderName
        ))

        let stream = service.transcribe(
            fileURL: fileURL,
            configuration: configuration,
            sessionID: sessionID
        )

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var knownDuration: Double?
            var currentProviderName = initialProviderName
            do {
                for try await update in stream {
                    guard self.activeSessionID == sessionID else { return }
                    switch update {
                    case .inspected(let metadata):
                        knownDuration = metadata.durationSeconds
                        self.progressStatusLabel.stringValue = self.loc.s("voice.file.status.transcribing")
                        self.applyState(.transcribing(
                            fileName: metadata.fileName,
                            durationSeconds: metadata.durationSeconds,
                            providerName: currentProviderName
                        ))
                    case .resolvedProvider(let descriptor):
                        currentProviderName = descriptor.displayName
                        self.applyState(.transcribing(
                            fileName: fileName,
                            durationSeconds: knownDuration,
                            providerName: currentProviderName
                        ))
                    case .partialTranscript(let text):
                        self.transcriptTextView.string = text
                    case .completed(let text, let provider, let metadata):
                        self.activeTask = nil
                        self.activeSessionID = nil
                        self.applyState(.completed(
                            fileName: metadata.fileName,
                            durationSeconds: metadata.durationSeconds,
                            providerName: provider.displayName,
                            transcript: text
                        ))
                    }
                }
            } catch FileTranscriptionError.cancelled {
                guard self.activeSessionID == sessionID else { return }
                self.activeTask = nil
                self.activeSessionID = nil
                self.applyState(.cancelled(fileName: fileName, providerName: currentProviderName))
            } catch is CancellationError {
                guard self.activeSessionID == sessionID else { return }
                self.activeTask = nil
                self.activeSessionID = nil
                self.applyState(.cancelled(fileName: fileName, providerName: currentProviderName))
            } catch {
                guard self.activeSessionID == sessionID else { return }
                self.activeTask = nil
                self.activeSessionID = nil
                let message = TranscribeFilePresentation.errorMessage(for: error, localization: self.loc)
                self.applyState(.failed(
                    fileName: fileName,
                    durationSeconds: knownDuration,
                    providerName: currentProviderName,
                    message: message
                ))
            }
        }
    }

    /// Cancels an in-progress transcription, calls `cancel(sessionID:)` on the underlying
    /// `SpeechRecognizer`, and resets the sheet cleanly.
    func cancelTranscription() {
        let sessionID = activeSessionID
        let fileName = activeFileURL?.lastPathComponent ?? ""
        let providerName = configurationProvider().preferredProviderDisplayName
        cancelActiveTaskOnly()
        if let sessionID {
            Task { [service] in
                await service.cancel(sessionID: sessionID)
            }
        }
        applyState(.cancelled(fileName: fileName, providerName: providerName))
    }

    private func cancelActiveTaskOnly() {
        let previousSessionID = activeSessionID
        activeSessionID = nil
        activeTask?.cancel()
        activeTask = nil
        if let previousSessionID {
            Task { [service] in
                await service.cancel(sessionID: previousSessionID)
            }
        }
    }

    func applyState(_ newState: State) {
        state = newState
        copyFeedbackWorkItem?.cancel()
        copyButton.title = loc.s("voice.file.action.copy")

        switch newState {
        case .idle:
            subtitleLabel.stringValue = loc.s("voice.file.status.empty")
            progressRow.isHidden = true
            progressSpinner.stopAnimation(nil)
            errorBanner.isHidden = true
            transcriptTextView.string = ""
            leftActionButton.title = loc.s("voice.file.action.transcribeAnother")
            setResultActionsEnabled(false)

        case .transcribing(let fileName, let durationSeconds, let providerName):
            subtitleLabel.stringValue = TranscribeFilePresentation.subtitle(
                fileName: fileName,
                durationSeconds: durationSeconds,
                localization: loc
            )
            providerBadge.update(text: providerName, tint: DevTypeTheme.statusBlue)
            progressStatusLabel.stringValue = durationSeconds == nil
                ? loc.s("voice.file.status.preparing")
                : loc.s("voice.file.status.transcribing")
            progressRow.isHidden = false
            progressSpinner.startAnimation(nil)
            errorBanner.isHidden = true
            leftActionButton.title = loc.s("common.cancel")
            setResultActionsEnabled(false)

        case .completed(let fileName, let durationSeconds, let providerName, let transcript):
            subtitleLabel.stringValue = TranscribeFilePresentation.subtitle(
                fileName: fileName,
                durationSeconds: durationSeconds,
                localization: loc
            )
            providerBadge.update(text: providerName, tint: DevTypeTheme.statusGreen)
            progressRow.isHidden = true
            progressSpinner.stopAnimation(nil)
            errorBanner.isHidden = true
            transcriptTextView.string = transcript
            leftActionButton.title = loc.s("voice.file.action.transcribeAnother")
            setResultActionsEnabled(!transcript.isEmpty)

        case .failed(let fileName, let durationSeconds, let providerName, let message):
            subtitleLabel.stringValue = TranscribeFilePresentation.subtitle(
                fileName: fileName,
                durationSeconds: durationSeconds,
                localization: loc
            )
            providerBadge.update(text: providerName, tint: DevTypeTheme.accentBright)
            progressRow.isHidden = true
            progressSpinner.stopAnimation(nil)
            errorMessageLabel.stringValue = message
            errorBanner.isHidden = false
            leftActionButton.title = loc.s("voice.file.action.transcribeAnother")
            setResultActionsEnabled(false)

        case .cancelled(let fileName, let providerName):
            subtitleLabel.stringValue = fileName.isEmpty
                ? loc.s("voice.file.status.empty")
                : fileName
            providerBadge.update(text: providerName, tint: DevTypeTheme.statusOrange)
            progressRow.isHidden = true
            progressSpinner.stopAnimation(nil)
            errorBanner.isHidden = true
            transcriptTextView.string = ""
            leftActionButton.title = loc.s("voice.file.action.transcribeAnother")
            setResultActionsEnabled(false)
        }
    }

    private func setResultActionsEnabled(_ enabled: Bool) {
        saveButton.isEnabled = enabled
        copyButton.isEnabled = enabled
        insertButton.isEnabled = enabled
    }

    private var completedTranscript: String? {
        if case .completed(_, _, _, let transcript) = state, !transcript.isEmpty {
            return transcript
        }
        return nil
    }

    // MARK: - Actions

    @objc private func leftActionClicked() {
        if case .transcribing = state {
            cancelTranscription()
        } else {
            presentPickerAndTranscribe(sourceApp: sourceApp)
        }
    }

    @objc private func copyTranscriptAction() {
        guard let transcript = completedTranscript else { return }
        if PasteboardBroker.shared.writeUserClipboardString(transcript) {
            copyButton.title = loc.s("voice.file.action.copied")
            ToastPanel.show(loc.s("voice.file.action.copied"), symbol: "doc.on.doc")
            copyFeedbackWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.copyButton.title = self.loc.s("voice.file.action.copy")
            }
            copyFeedbackWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
        } else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.copyFailed.title"),
                message: loc.s("activity.recovery.copyFailed.message"),
                window: window
            )
        }
    }

    @objc private func insertTranscriptAction() {
        guard let transcript = completedTranscript else { return }
        window?.orderOut(nil)
        onInsertTranscript(transcript, sourceApp)
    }

    @objc private func saveTranscriptAction() {
        guard let transcript = completedTranscript else { return }
        let panel = NSSavePanel()
        panel.title = loc.s("voice.file.savePanel.title")
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let stem = activeFileURL?.deletingPathExtension().lastPathComponent ?? "transcript"
        panel.nameFieldStringValue = "\(stem).txt"

        let handleSave: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let destination = panel.url else { return }
            do {
                try transcript.write(to: destination, atomically: true, encoding: .utf8)
                ToastPanel.show(
                    self.loc.s("voice.file.savePanel.saved", destination.lastPathComponent),
                    symbol: "checkmark.circle.fill"
                )
            } catch {
                DevTypeAlert.warn(
                    title: self.loc.s("voice.file.savePanel.failed.title"),
                    message: self.loc.s("voice.file.savePanel.failed.message", error.localizedDescription),
                    window: self.window
                )
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleSave)
        } else {
            handleSave(panel.runModal())
        }
    }

    @objc private func openVoicePreferencesAction() {
        onOpenVoicePreferences()
    }

    @objc private func windowWillClose() {
        cancelActiveTaskOnly()
    }

    // MARK: - Default audio file picker

    private static func defaultAudioFilePicker(
        for parentWindow: NSWindow?,
        completion: @escaping (URL?) -> Void
    ) {
        let loc = LocalizationManager.shared
        let panel = NSOpenPanel()
        panel.title = loc.s("voice.file.openPanel.title")
        panel.prompt = loc.s("voice.file.openPanel.prompt")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = TranscribeFilePresentation.supportedAudioContentTypes

        if let parentWindow {
            panel.beginSheetModal(for: parentWindow) { response in
                completion(response == .OK ? panel.url : nil)
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            let response = panel.runModal()
            completion(response == .OK ? panel.url : nil)
        }
    }
}
