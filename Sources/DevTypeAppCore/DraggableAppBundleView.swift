import AppKit
import ExpanderEngine

/// Inline recessed card that lets users drag `DevType.app` directly into macOS
/// System Settings (Input Monitoring or Accessibility) or reveal the active bundle
/// in Finder via keyboard or VoiceOver.
final class DraggableAppBundleView: ThemedSurfaceView, NSDraggingSource {
    enum Target: Equatable {
        case inputMonitoring
        case accessibility
        case general
    }

    private static let dragThreshold: CGFloat = 3.0

    private let bundleURLProvider: () -> URL
    private let isPackagedProvider: () -> Bool
    private let iconProvider: () -> NSImage?
    private let revealHandler: (URL) -> Void
    private let loc: LocalizationManager

    private var target: Target
    private var mouseDownLocation: NSPoint?

    private let dragGripView = NSImageView()
    private let iconTile = ThemedSurfaceView(
        background: { DevTypeTheme.subtleControlFill },
        border: { DevTypeTheme.accent.withAlphaComponent(0.30) },
        borderWidth: 1,
        cornerRadius: 10,
        masksToBounds: true,
        observesDisplayOptions: true
    )
    private let appIconView = NSImageView()
    private let textStack = NSStackView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let revealButton: CapsuleButton

    var isDragEnabled: Bool {
        isPackagedProvider()
    }

    init(
        target: Target = .general,
        bundleURLProvider: @escaping () -> URL = { Bundle.main.bundleURL },
        isPackagedProvider: @escaping () -> Bool = { ProcessIdentity.shared.isPackaged },
        iconProvider: @escaping () -> NSImage? = { NSApplication.shared.applicationIconImage },
        revealHandler: @escaping (URL) -> Void = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        },
        loc: LocalizationManager = .shared
    ) {
        self.target = target
        self.bundleURLProvider = bundleURLProvider
        self.isPackagedProvider = isPackagedProvider
        self.iconProvider = iconProvider
        self.revealHandler = revealHandler
        self.loc = loc
        self.revealButton = CapsuleButton(
            title: loc.s("permission.drag.revealInFinder"),
            style: .secondary
        )

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 10
        startObservingDisplayOptions()

        setupSubviews()
        revealButton.target = self
        revealButton.action = #selector(revealInFinderClicked)
        revealButton.keyEquivalent = ""

        updateThemeProviders()
        refreshLocalization()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Setup

    private func setupSubviews() {
        dragGripView.translatesAutoresizingMaskIntoConstraints = false
        dragGripView.imageScaling = .scaleProportionallyDown

        iconTile.translatesAutoresizingMaskIntoConstraints = false
        appIconView.translatesAutoresizingMaskIntoConstraints = false
        appIconView.imageScaling = .scaleProportionallyUpOrDown
        appIconView.image = resolvedIconImage()
        iconTile.addSubview(appIconView)

        titleLabel.font = DevTypeTheme.font(13, .semibold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.preferredMaxLayoutWidth = 240
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        subtitleLabel.font = DevTypeTheme.font(11.5)
        subtitleLabel.textColor = DevTypeTheme.textSecondary
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 0
        subtitleLabel.preferredMaxLayoutWidth = 240
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        revealButton.translatesAutoresizingMaskIntoConstraints = false
        revealButton.setContentHuggingPriority(.required, for: .horizontal)
        revealButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(dragGripView)
        addSubview(iconTile)
        addSubview(textStack)
        addSubview(revealButton)

        NSLayoutConstraint.activate([
            dragGripView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dragGripView.centerYAnchor.constraint(equalTo: iconTile.centerYAnchor),
            dragGripView.widthAnchor.constraint(equalToConstant: 14),
            dragGripView.heightAnchor.constraint(equalToConstant: 14),

            iconTile.leadingAnchor.constraint(equalTo: dragGripView.trailingAnchor, constant: 6),
            iconTile.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconTile.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
            iconTile.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
            iconTile.widthAnchor.constraint(equalToConstant: 42),
            iconTile.heightAnchor.constraint(equalToConstant: 42),

            appIconView.topAnchor.constraint(equalTo: iconTile.topAnchor, constant: 3),
            appIconView.leadingAnchor.constraint(equalTo: iconTile.leadingAnchor, constant: 3),
            appIconView.trailingAnchor.constraint(equalTo: iconTile.trailingAnchor, constant: -3),
            appIconView.bottomAnchor.constraint(equalTo: iconTile.bottomAnchor, constant: -3),

            textStack.leadingAnchor.constraint(equalTo: iconTile.trailingAnchor, constant: 12),
            textStack.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: revealButton.leadingAnchor, constant: -12),

            revealButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            revealButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    // MARK: - Configuration & Localization

    func configure(target: Target) {
        self.target = target
        updateThemeProviders()
        refreshLocalization()
    }

    func refreshLocalization() {
        let packaged = isDragEnabled
        appIconView.image = resolvedIconImage()

        let gripTint = packaged ? DevTypeTheme.textSecondary : DevTypeTheme.textTertiary
        dragGripView.image = DevTypeTheme.tintedSymbol(
            "line.3.horizontal",
            size: 12,
            weight: .medium,
            color: gripTint,
            description: loc.s("ax.symbol.dragHandle")
        )
        dragGripView.alphaValue = packaged ? 0.85 : 0.35
        iconTile.alphaValue = packaged ? 1.0 : 0.45

        if packaged {
            switch target {
            case .inputMonitoring:
                titleLabel.stringValue = loc.s("permission.drag.title.inputMonitoring")
                subtitleLabel.stringValue = loc.s("permission.drag.subtitle.inputMonitoring")
            case .accessibility:
                titleLabel.stringValue = loc.s("permission.drag.title.accessibility")
                subtitleLabel.stringValue = loc.s("permission.drag.subtitle.accessibility")
            case .general:
                titleLabel.stringValue = loc.s("permission.drag.title.general")
                subtitleLabel.stringValue = loc.s("permission.drag.subtitle.general")
            }
        } else {
            titleLabel.stringValue = loc.s("permission.drag.unpackaged.title")
            subtitleLabel.stringValue = loc.s("permission.drag.unpackaged.subtitle")
        }

        let revealTitle = loc.s("permission.drag.revealInFinder")
        revealButton.title = revealTitle
        revealButton.setAccessibilityLabel(revealTitle)
        revealButton.setAccessibilityHelp(loc.s("permission.drag.ax.revealHelp"))

        iconTile.dtApplyAccessibility(
            role: .image,
            label: loc.s("permission.drag.ax.iconLabel"),
            help: packaged ? loc.s("permission.drag.ax.iconHelp") : loc.s("permission.drag.unpackaged.subtitle")
        )
        iconTile.toolTip = packaged ? titleLabel.stringValue : subtitleLabel.stringValue
        dragGripView.toolTip = iconTile.toolTip

        window?.invalidateCursorRects(for: self)
    }

    private func updateThemeProviders() {
        let packaged = isDragEnabled
        backgroundColorProvider = { DevTypeTheme.editorWellBackgroundStrong }
        borderWidthProvider = { DevTypeAccessibility.increaseContrast ? 1.5 : 1.0 }
        borderColorProvider = {
            if packaged {
                return DevTypeAccessibility.increaseContrast
                    ? DevTypeTheme.accent.withAlphaComponent(0.80)
                    : DevTypeTheme.accent.withAlphaComponent(0.35)
            }
            return DevTypeTheme.hairline
        }
        iconTile.borderColorProvider = {
            if packaged {
                return DevTypeAccessibility.increaseContrast
                    ? DevTypeTheme.accent.withAlphaComponent(0.75)
                    : DevTypeTheme.accent.withAlphaComponent(0.30)
            }
            return DevTypeTheme.hairline
        }
        applyThemeColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshLocalization()
    }

    override func layout() {
        super.layout()
        let availableWidth = floor(textStack.bounds.width)
        if availableWidth > 40 {
            var changed = false
            if abs(titleLabel.preferredMaxLayoutWidth - availableWidth) > 0.5 {
                titleLabel.preferredMaxLayoutWidth = availableWidth
                changed = true
            }
            if abs(subtitleLabel.preferredMaxLayoutWidth - availableWidth) > 0.5 {
                subtitleLabel.preferredMaxLayoutWidth = availableWidth
                changed = true
            }
            if changed {
                super.layout()
            }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard isDragEnabled else { return }
        let dragRegion = dragGripView.frame.union(iconTile.frame)
        if !dragRegion.isEmpty {
            addCursorRect(dragRegion, cursor: .openHand)
        }
    }

    // MARK: - Actions

    @objc private func revealInFinderClicked() {
        revealHandler(bundleURLProvider())
    }

    // MARK: - Drag Initiation & NSDraggingSource

    private func resolvedIconImage() -> NSImage {
        iconProvider()
            ?? DevTypeTheme.load3DLogoImage(size: NSSize(width: 48, height: 48))
            ?? NSImage(size: NSSize(width: 48, height: 48))
    }

    func makeDraggingItems() -> [NSDraggingItem] {
        guard isDragEnabled else { return [] }
        let url = bundleURLProvider()
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let iconSize = NSSize(width: 48, height: 48)
        let sourceImage = resolvedIconImage()
        let dragImage = (sourceImage.copy() as? NSImage) ?? sourceImage
        dragImage.size = iconSize
        let origin = iconTile.frame.origin
        let frame = NSRect(origin: origin, size: iconSize)
        item.setDraggingFrame(frame, contents: dragImage)
        return [item]
    }

    func sourceOperationMask(for context: NSDraggingContext) -> NSDragOperation {
        _ = context
        return isDragEnabled ? .copy : []
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        _ = session
        return sourceOperationMask(for: context)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard isDragEnabled, !revealButton.frame.contains(point) else {
            mouseDownLocation = nil
            super.mouseDown(with: event)
            return
        }
        mouseDownLocation = point
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragEnabled, let start = mouseDownLocation else {
            super.mouseDragged(with: event)
            return
        }
        let current = convert(event.locationInWindow, from: nil)
        let distance = hypot(current.x - start.x, current.y - start.y)
        guard distance >= Self.dragThreshold else { return }

        let items = makeDraggingItems()
        guard !items.isEmpty else { return }
        mouseDownLocation = nil
        beginDraggingSession(with: items, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownLocation = nil
        super.mouseUp(with: event)
    }

    // MARK: - Testing hooks

    var targetForTesting: Target { target }
    var titleTextForTesting: String { titleLabel.stringValue }
    var subtitleTextForTesting: String { subtitleLabel.stringValue }
    var revealButtonForTesting: CapsuleButton { revealButton }
    var iconTileForTesting: NSView { iconTile }
}
