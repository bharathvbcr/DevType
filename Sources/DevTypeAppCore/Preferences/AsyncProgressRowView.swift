import AppKit
import ExpanderEngine

/// Reusable inline progress row for Preferences cards that binds directly to an
/// `AsyncOperationCenter` kind. Automatically hides when idle and reattaches to
/// any running operation when Preferences reopens.
@MainActor
final class AsyncProgressRowView: PreferenceRowView {

    private let operationCenter: AsyncOperationCenter
    private let kind: AsyncOperationKind
    private let loc: LocalizationManager
    private let captionText: String?

    private var observerToken: UUID?
    private(set) var displayedOperation: AsyncOperation?

    private let spinner = NSProgressIndicator()
    private let iconBadge: IconBadgeView
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let cancelButton: NSButton
    private let progressBar = AsyncProgressBarView()
    private let footerRow = NSStackView()
    private let captionLabel: NSTextField
    private let percentLabel: NSTextField

    init(
        operationCenter: AsyncOperationCenter = .shared,
        kind: AsyncOperationKind,
        symbol: String = "arrow.down.circle",
        caption: String? = nil,
        loc: LocalizationManager = .shared
    ) {
        self.operationCenter = operationCenter
        self.kind = kind
        self.loc = loc
        self.captionText = caption

        self.iconBadge = IconBadgeView(
            symbol: symbol,
            tint: DevTypeTheme.accent,
            size: 28,
            pointSize: 13
        )
        self.titleLabel = DevTypeTheme.makeLabel(
            "",
            style: .footnote,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        self.detailLabel = DevTypeTheme.makeLabel(
            "",
            style: .micro,
            weight: .regular,
            family: .monospacedDigit,
            color: DevTypeTheme.textSecondary
        )
        self.cancelButton = DevTypeTheme.makeButton(
            title: loc.s("common.cancel"),
            target: nil,
            action: nil,
            style: .caption2
        )
        self.captionLabel = DevTypeTheme.makeLabel(
            caption ?? "",
            style: .tiny,
            color: DevTypeTheme.textTertiary
        )
        self.percentLabel = DevTypeTheme.makeLabel(
            "",
            style: .tiny,
            weight: .medium,
            family: .monospacedDigit,
            color: DevTypeTheme.textTertiary
        )

        super.init(frame: .zero)
        setupLayout()
        ThemeEngine.shared.register(self, applyImmediately: false)
        observerToken = operationCenter.addObserver(deliverInitial: true) { [weak self] operations in
            guard let self else { return }
            self.displayedOperation = operations.first { $0.kind == self.kind }
            self.applyCurrentOperation()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observerToken {
            operationCenter.removeObserver(observerToken)
        }
    }

    override func applyTheme(_ snapshot: ThemeSnapshot) {
        super.applyTheme(snapshot)
        updateContainerColors()
        applyCurrentOperation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateContainerColors()
    }

    private func setupLayout() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = DevTypeTheme.Radius.control
        layer?.borderWidth = 1
        updateContainerColors()

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let headerRow = NSStackView(views: [iconBadge, spinner, textStack, spacer, cancelButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        footerSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        footerRow.setViews([captionLabel, footerSpacer, percentLabel], in: .leading)
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let rootStack = NSStackView(views: [headerRow, progressBar, footerRow])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            progressBar.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 5),
            footerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])

        isHidden = true
    }

    private func updateContainerColors() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = DevTypeTheme.contrastOverlay(0.045).cgColor
            layer?.borderColor = DevTypeTheme.hairline.cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    private func applyCurrentOperation() {
        guard let operation = displayedOperation else {
            spinner.stopAnimation(nil)
            isHidden = true
            return
        }

        isHidden = false
        titleLabel.stringValue = operation.title
        detailLabel.stringValue = operation.detail ?? ""
        detailLabel.isHidden = (operation.detail ?? "").isEmpty

        cancelButton.isHidden = !operation.isCancellable
        cancelButton.title = loc.s("common.cancel")
        cancelButton.setAccessibilityLabel(loc.s("ax.activity.cancel", operation.title))

        switch operation.progress {
        case .indeterminate:
            iconBadge.isHidden = true
            spinner.isHidden = false
            if DevTypeAccessibility.reduceMotion {
                spinner.stopAnimation(nil)
            } else {
                spinner.startAnimation(nil)
            }
            progressBar.isHidden = true
            percentLabel.stringValue = ""
            percentLabel.isHidden = true

        case .determinate:
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            iconBadge.isHidden = false
            let fraction = operation.progress.clampedFraction ?? 0
            progressBar.isHidden = false
            progressBar.fraction = fraction
            let percent = Int((fraction * 100).rounded())
            percentLabel.stringValue = "\(percent)%"
            percentLabel.isHidden = false
        }

        let hasCaption = !(captionText ?? "").isEmpty
        captionLabel.stringValue = captionText ?? ""
        captionLabel.isHidden = !hasCaption
        footerRow.isHidden = !hasCaption && percentLabel.isHidden

        let axSummary = [operation.title, operation.detail]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        setAccessibilityLabel(axSummary)
    }

    @objc private func cancelTapped() {
        guard let operation = displayedOperation else { return }
        operationCenter.cancel(id: operation.id)
    }

    // MARK: - Test Hooks

    var cancelButtonForTesting: NSButton { cancelButton }
    var progressFractionForTesting: Double { progressBar.fraction }
    var isProgressBarHiddenForTesting: Bool { progressBar.isHidden }
}
