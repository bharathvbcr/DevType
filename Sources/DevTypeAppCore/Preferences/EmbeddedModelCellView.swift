import AppKit
import ExpanderEngine

/// Non-scrolling `NSScrollView` wrapper for an embedded `NSTableView` whose height tracks its
/// content so scroll-wheel gestures pass directly to the enclosing preferences `NSScrollView`.
@MainActor
final class NonScrollingTableScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

/// Accessible, Dynamic Type-reactive `NSTableCellView` for a single curated local LLM row inside
/// `AIPreferencesViewController`'s embedded model catalog table.
@MainActor
final class EmbeddedModelCellView: NSTableCellView {
    static let cellIdentifier = NSUserInterfaceItemIdentifier("prefs.ai.embeddedModelCell")

    let nameLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote,
        weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    let statusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    let progressBar = NSProgressIndicator()
    let primaryButton: CapsuleButton
    let deleteButton: CapsuleButton
    let infoStack: NSStackView
    let flowRow: AdaptiveFlowRow

    var onPrimaryAction: (() -> Void)?
    var onDeleteAction: (() -> Void)?

    override init(frame frameRect: NSRect) {
        let loc = LocalizationManager.shared
        primaryButton = CapsuleButton(
            title: loc.s("prefs.ai.models.action.download"),
            symbol: "arrow.down.circle",
            style: .secondary
        )
        deleteButton = CapsuleButton(
            title: loc.s("prefs.ai.models.action.delete"),
            symbol: "trash",
            style: .secondary
        )
        infoStack = NSStackView(views: [nameLabel, statusLabel, progressBar])
        flowRow = AdaptiveFlowRow(
            views: [infoStack, primaryButton, deleteButton],
            horizontalSpacing: 10,
            rowSpacing: 6
        )
        super.init(frame: frameRect)
        identifier = Self.cellIdentifier
        setUpViewHierarchy()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setUpViewHierarchy() {
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        primaryButton.target = self
        primaryButton.action = #selector(primaryButtonClicked)

        deleteButton.target = self
        deleteButton.action = #selector(deleteButtonClicked)
        deleteButton.isHidden = true

        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 3
        infoStack.translatesAutoresizingMaskIntoConstraints = false
        infoStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        infoStack.setContentHuggingPriority(.required, for: .vertical)
        infoStack.setContentCompressionResistancePriority(.required, for: .vertical)

        addSubview(flowRow)

        let preferredProgressWidth = progressBar.widthAnchor.constraint(equalToConstant: 180)
        preferredProgressWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            preferredProgressWidth,
            progressBar.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
            progressBar.widthAnchor.constraint(lessThanOrEqualTo: infoStack.widthAnchor),
            flowRow.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            flowRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            flowRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            flowRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])
    }

    /// Configures labels, progress bar animation binding, action controls, and VoiceOver
    /// metadata for `model`. Returns `true` if `progressBar`, `primaryButton`, or `deleteButton`
    /// visibility changed so the owning `NSTableView` can invalidate row heights.
    @discardableResult
    func configure(
        model: CuratedLocalModel,
        state: LocalModelDownloadState,
        isActive: Bool,
        localization: LocalizationManager = .shared
    ) -> Bool {
        let wasProgressHidden = progressBar.isHidden
        let wasPrimaryHidden = primaryButton.isHidden
        let wasDeleteHidden = deleteButton.isHidden

        let titleSuffix = model.isRecommended ? " · \(localization.s("prefs.ai.models.recommended"))" : ""
        let titleText = "\(model.displayName) (\(model.quantization), \(model.formattedSize))\(titleSuffix)"
        nameLabel.stringValue = titleText

        primaryButton.identifier = NSUserInterfaceItemIdentifier(model.id)
        deleteButton.identifier = NSUserInterfaceItemIdentifier(model.id)
        deleteButton.title = localization.s("prefs.ai.models.action.delete")
        deleteButton.setAccessibilityLabel(
            localization.s("prefs.ai.models.ax.action.delete", model.displayName)
        )

        let statusText: String
        switch state {
        case .notDownloaded:
            statusText = localization.s("prefs.ai.models.status.notDownloaded")
            statusLabel.textColor = DevTypeTheme.textSecondary
            progressBar.isIndeterminate = false
            progressBar.dtBindIndeterminateProgress(isRunning: false)
            progressBar.isHidden = true
            progressBar.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.progress.download", model.displayName)
            )
            primaryButton.isHidden = false
            primaryButton.title = localization.s("prefs.ai.models.action.download")
            primaryButton.setSymbol("arrow.down.circle")
            primaryButton.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.action.download", model.displayName)
            )
            deleteButton.isHidden = true

        case .downloading(let progress):
            let percent = Int((progress * 100).rounded())
            statusText = localization.s("prefs.ai.models.status.downloading", percent)
            statusLabel.textColor = DevTypeTheme.accent
            progressBar.isIndeterminate = false
            progressBar.dtBindIndeterminateProgress(isRunning: false)
            progressBar.doubleValue = progress * 100
            progressBar.isHidden = false
            progressBar.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.progress.download", model.displayName)
            )
            primaryButton.isHidden = false
            primaryButton.title = localization.s("prefs.ai.models.action.cancel")
            primaryButton.setSymbol("xmark.circle")
            primaryButton.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.action.cancel", model.displayName)
            )
            deleteButton.isHidden = true

        case .verifying:
            statusText = localization.s("prefs.ai.models.status.verifying")
            statusLabel.textColor = DevTypeTheme.accent
            progressBar.isIndeterminate = true
            progressBar.isHidden = false
            progressBar.dtBindIndeterminateProgress(isRunning: true)
            progressBar.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.progress.verifying", model.displayName)
            )
            primaryButton.isHidden = false
            primaryButton.title = localization.s("prefs.ai.models.action.cancel")
            primaryButton.setSymbol("xmark.circle")
            primaryButton.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.action.cancel", model.displayName)
            )
            deleteButton.isHidden = true

        case .installed:
            statusText = localization.s(
                isActive ? "prefs.ai.models.status.active" : "prefs.ai.models.status.installed"
            )
            statusLabel.textColor = isActive ? DevTypeTheme.statusGreen : DevTypeTheme.textSecondary
            progressBar.isIndeterminate = false
            progressBar.dtBindIndeterminateProgress(isRunning: false)
            progressBar.isHidden = true
            progressBar.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.progress.download", model.displayName)
            )
            primaryButton.isHidden = isActive
            primaryButton.title = localization.s("prefs.ai.models.action.use")
            primaryButton.setSymbol("checkmark.circle")
            primaryButton.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.action.use", model.displayName)
            )
            deleteButton.isHidden = false

        case .failed(let message):
            statusText = localization.s("prefs.ai.models.status.failed", message)
            statusLabel.textColor = DevTypeTheme.statusOrange
            progressBar.isIndeterminate = false
            progressBar.dtBindIndeterminateProgress(isRunning: false)
            progressBar.isHidden = true
            progressBar.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.progress.download", model.displayName)
            )
            primaryButton.isHidden = false
            primaryButton.title = localization.s("prefs.ai.models.action.download")
            primaryButton.setSymbol("arrow.down.circle")
            primaryButton.setAccessibilityLabel(
                localization.s("prefs.ai.models.ax.action.download", model.displayName)
            )
            deleteButton.isHidden = true
        }

        statusLabel.stringValue = statusText
        setAccessibilityTitle(
            localization.s("prefs.ai.models.ax.rowTitle", titleText, statusText)
        )

        flowRow.invalidateLayout()
        return wasProgressHidden != progressBar.isHidden
            || wasPrimaryHidden != primaryButton.isHidden
            || wasDeleteHidden != deleteButton.isHidden
    }

    func invalidateFlowLayout() {
        flowRow.invalidateLayout()
        needsLayout = true
    }

    @objc private func primaryButtonClicked() {
        onPrimaryAction?()
    }

    @objc private func deleteButtonClicked() {
        onDeleteAction?()
    }
}
