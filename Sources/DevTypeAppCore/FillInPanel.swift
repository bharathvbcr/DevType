import AppKit
import ExpanderEngine

/// Floating glass panel that collects fill-in values before an expansion completes.
enum FillInPanel {
    static let singlePaneWidth: CGFloat = 460
    static let splitPaneWidth: CGFloat = 740

    /// Single-instance state. Two stacked forms would each hold a matching
    /// suspension and silently disable expansion app-wide until both were dealt
    /// with — and pixel-identical centered forms make the stack invisible.
    private static var activePanel: FormKeyablePanel?
    private static var activeSessionID: UUID?
    private static var activeFinish: (([Int: String]?) -> Void)?
    private static var activeController: FillInFormController?
    private static var activeDraftKey: FillInDraftStore.Key?
    private static var activeDraftStore: FillInDraftStore?

    @discardableResult
    static func present(
        title: String,
        fields: [FillField],
        loc: LocalizationManager = .shared,
        draftStore: FillInDraftStore = .shared,
        historyStore: FillInHistoryStore = .shared,
        allowsValueRetention: Bool = true,
        aboveWindow: NSWindow? = nil,
        sourceApp: NSRunningApplication? = nil,
        armedFocusPID: pid_t? = nil,
        preview: (([Int: String]) -> FillInPreview)? = nil,
        completion: @escaping ([Int: String]?) -> Void
    ) -> NSPanel {
        // A second fill-in request cancels the pending form instead of stacking:
        // finishing with nil releases its suspension and re-injects the old trigger.
        activeFinish?(nil)

        let draftKey = FillInDraftStore.Key(title: title, fields: fields)
        let restoredDraft = draftStore.restore(for: draftKey)
        let historyKey = FillInHistoryStore.Key(title: title, fields: fields)
        let rememberedValues: [Int: String]? = (allowsValueRetention && restoredDraft == nil)
            ? historyStore.restore(for: historyKey, fields: fields)
            : nil

        let initialWidth = preview == nil ? singlePaneWidth : splitPaneWidth
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? loc.s("fillin.title")
            : title
        let panel = InteractiveOverlayCoordinator.shared.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: initialWidth, height: 240),
            keyboardPolicy: .form,
            title: resolvedTitle,
            aboveWindow: aboveWindow
        )
        panel.autorecalculatesKeyViewLoop = false

        var finished = false
        var sessionID: UUID?
        let finish: ([Int: String]?) -> Void = { values in
            guard !finished else { return }
            finished = true
            let closingSessionID = sessionID
            if activePanel === panel {
                activePanel = nil
                activeSessionID = nil
                activeFinish = nil
                activeController = nil
                activeDraftKey = nil
                activeDraftStore = nil
            }
            InteractiveOverlayCoordinator.shared.dismiss(
                sessionID: closingSessionID,
                kind: .fillIn
            )
            completion(values)
        }

        let controller = FillInFormController(
            title: resolvedTitle,
            fields: fields,
            restoredDraft: restoredDraft,
            rememberedValues: rememberedValues,
            loc: loc,
            preview: preview,
            onSubmit: { values in
                draftStore.clear(for: draftKey)
                if allowsValueRetention {
                    historyStore.save(values, for: historyKey, fields: fields)
                }
                finish(values)
            },
            onCancel: { finish(nil) },
            onClearDraft: {
                draftStore.clear(for: draftKey)
            },
            onClearRemembered: {
                if allowsValueRetention {
                    historyStore.clear(for: historyKey)
                }
            }
        )
        panel.contentView = controller.view
        controller.sizeLock = panel.dtLockContentSize(
            fitting: controller.sizingPolicy,
            scrollContainer: controller.sheetScrollContainer,
            preferredBodyHeightProvider: { [weak controller] in
                controller?.preferredBodyHeight() ?? 0
            }
        )
        panel.submitHandler = { [weak controller] in
            controller?.submitFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }
        panel.center()

        activePanel = panel
        activeFinish = finish
        activeController = controller
        activeDraftKey = draftKey
        activeDraftStore = draftStore

        let session = InteractiveOverlayCoordinator.shared.present(
            kind: .fillIn,
            panel: panel,
            aboveWindow: aboveWindow,
            sourceApp: sourceApp,
            armedFocusPID: armedFocusPID,
            accessibleController: controller,
            afterOrder: {
                controller.focusFirstField()
            },
            shouldIgnoreOutsideDismiss: {
                activeController?.isPinned == true
            },
            onOutsideDismiss: {
                dismissFromOutsideInteraction()
            },
            onSuperseded: {
                finish(nil)
            },
            onWindowClosed: {
                finish(nil)
            }
        )
        sessionID = session.id
        if activePanel === panel {
            activeSessionID = session.id
        }
        return panel
    }

    // MARK: - Dismissal on outside interaction

    /// An abandoned unpinned form keeps matching suspended invisibly everywhere —
    /// the menu bar still shows Active and nothing on screen says why. When unpinned,
    /// any outside interaction caches dirty values as an in-memory draft and finishes
    /// the form so matching resumes immediately. When pinned, outside interactions
    /// are ignored so the user can copy values from other apps.
    static func dismissFromOutsideInteraction() {
        guard activePanel != nil else { return }
        if activeController?.isPinned == true { return }

        if let controller = activeController,
           let draftKey = activeDraftKey,
           let draftStore = activeDraftStore {
            if controller.isDirty {
                draftStore.save(controller.collectValues(), for: draftKey)
            } else if controller.hadRestoredDraft {
                draftStore.clear(for: draftKey)
            }
        }

        let finish = activeFinish
        activePanel = nil
        activeSessionID = nil
        activeFinish = nil
        activeController = nil
        activeDraftKey = nil
        activeDraftStore = nil
        finish?(nil)
    }
}

// MARK: - Draft restored banner

/// Compact appearance-reactive banner displayed when an in-memory draft is restored.
private final class FillInDraftBannerView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        DevTypeTheme.accent.withAlphaComponent(0.11).setFill()
        path.fill()
        DevTypeTheme.accent.withAlphaComponent(0.32).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

// MARK: - Form controller

final class FillInFormController: AccessiblePanelController,
    NSTextFieldDelegate,
    NSTextViewDelegate,
    ThemeReactive {
    private let formTitle: String
    private let fields: [FillField]
    private let restoredDraft: [Int: String]?
    private let rememberedValues: [Int: String]?
    private let loc: LocalizationManager
    private let previewProvider: (([Int: String]) -> FillInPreview)?
    private let onSubmit: ([Int: String]) -> Void
    private let onCancel: () -> Void
    private let onClearDraft: () -> Void
    private let onClearRemembered: () -> Void
    private var lastPreviewFailureMessage: String?

    let sheetScrollContainer = ThemedSheetScrollContainer()
    weak var sizeLock: WindowContentSizeLock?

    private var defaultValues: [Int: String] = [:]
    private var initialValues: [Int: String] = [:]
    private var values: [Int: String] = [:]
    private var textFields: [Int: GlassTextField] = [:]
    private var textViews: [Int: FocusObservableTextView] = [:]
    private var popups: [Int: FocusObservablePopUpButton] = [:]
    private var toggles: [Int: FocusObservableSwitch] = [:]
    var datePickers: [Int: FocusObservableDatePicker] = [:]
    var calendarDatePickers: [Int: FocusObservableDatePicker] = [:]
    private var dateFormats: [Int: String] = [:]
    private var resetButtons: [Int: GlassIconButton] = [:]
    private var fieldContainers: [Int: NSView] = [:]
    private var controlFieldIDs: [ObjectIdentifier: Int] = [:]
    private var orderedControls: [NSView] = []
    private var areaHeightConstraints: [NSLayoutConstraint] = []
    private(set) var activeFieldID: Int?
    private var previewTextView: NSTextView?
    private var previewBox: ThemedSurfaceView?
    private var previewErrorIcon: NSImageView?
    private var fieldsStack: NSStackView?

    private var showsPreview: Bool { previewProvider != nil }

    private var pinButton: GlassIconButton?
    private var draftBanner: FillInDraftBannerView?
    private var clearDraftButton: NSButton?
    private var rememberedBanner: FillInDraftBannerView?
    private var clearRememberedButton: NSButton?
    private var cancelButton: CapsuleButton?
    private var insertButton: CapsuleButton?
    private var formScrollTopToHeader: NSLayoutConstraint?
    private var formScrollTopToBanner: NSLayoutConstraint?

    private(set) var isPinned = false
    var hadRestoredDraft: Bool { restoredDraft != nil }
    var hadRememberedValues: Bool { !(rememberedValues?.isEmpty ?? true) }
    private var activeBanner: FillInDraftBannerView? { draftBanner ?? rememberedBanner }

    var firstFocusableControl: NSView? {
        for field in fields {
            switch field.kind {
            case .text:
                if let control = textFields[field.id], KeyViewLoopCoordinator.isEligible(control) {
                    return control
                }
            case .area:
                if let control = textViews[field.id], KeyViewLoopCoordinator.isEligible(control) {
                    return control
                }
            case .date:
                if let control = datePickers[field.id], KeyViewLoopCoordinator.isEligible(control) {
                    return control
                }
            default:
                continue
            }
        }
        return orderedControls.first { KeyViewLoopCoordinator.isEligible($0) } ?? orderedControls.first
    }

    override var keyViewLoopSections: [[NSView]] {
        let footerControls = [cancelButton, insertButton, pinButton].compactMap { $0 as NSView? }
        let bannerControls = [clearDraftButton, clearRememberedButton].compactMap { $0 as NSView? }
        return [orderedControls, footerControls, bannerControls]
    }

    override var preferredInitialFocusView: NSView? {
        firstFocusableControl
    }

    var isDirty: Bool {
        let baseline = hadRestoredDraft ? defaultValues : initialValues
        return collectValues() != baseline
    }

    var sizingPolicy: WindowContentSizeLock.FittingPolicy {
        WindowContentSizeLock.FittingPolicy(
            baseWidth: showsPreview ? FillInPanel.splitPaneWidth : FillInPanel.singlePaneWidth,
            minHeight: showsPreview ? 360 : 240,
            maxHeight: 540
        )
    }

    init(
        title: String,
        fields: [FillField],
        restoredDraft: [Int: String]?,
        rememberedValues: [Int: String]? = nil,
        loc: LocalizationManager,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        preview: (([Int: String]) -> FillInPreview)?,
        onSubmit: @escaping ([Int: String]) -> Void,
        onCancel: @escaping () -> Void,
        onClearDraft: @escaping () -> Void,
        onClearRemembered: @escaping () -> Void = {}
    ) {
        self.formTitle = title
        self.fields = fields
        self.restoredDraft = restoredDraft
        self.rememberedValues = rememberedValues
        self.loc = loc
        self.previewProvider = preview
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self.onClearDraft = onClearDraft
        self.onClearRemembered = onClearRemembered
        self.activeFieldID = fields.first?.id
        super.init(announcementCoordinator: announcementCoordinator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func preferredBodyHeight() -> CGFloat {
        guard showsPreview, let fieldsStack else { return 0 }
        fieldsStack.layoutSubtreeIfNeeded()
        let stackHeight = fieldsStack.fittingSize.height
        let bannerHeight = (activeBanner?.isHidden == false)
            ? ((activeBanner?.fittingSize.height ?? 30) + 24)
            : 0
        // Header (badge + padding + hairline) + top/bottom form insets.
        return stackHeight + bannerHeight + 96
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let scaledAreaHeight = snapshot.scaled(88)
        for constraint in areaHeightConstraints {
            constraint.constant = scaledAreaHeight
        }
        refreshPreview()
    }

    override func didRescueFocus(to view: NSView) {
        if let fieldID = controlFieldIDs[ObjectIdentifier(view)] {
            activeFieldID = fieldID
            refreshPreview()
        }
    }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(
            origin: .zero,
            size: NSSize(width: sizingPolicy.baseWidth, height: sizingPolicy.minHeight)
        )
        let root = glass.contentView
        root.addSubview(sheetScrollContainer)

        let body = sheetScrollContainer.bodyView
        let footer = sheetScrollContainer.footerView

        // Header
        let badge = IconBadgeView(symbol: "text.insert", tint: DevTypeTheme.accent, size: 32, pointSize: 14)
        let titleLabel = DevTypeTheme.makeLabel(formTitle, style: .subheadline, weight: .bold, color: DevTypeTheme.textPrimary)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        // The title is snippet-authored; it truncates in the header rather than widening the panel.
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.subtitle"),
            style: .micro,
            color: DevTypeTheme.textTertiary
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let headerText = NSStackView(views: [titleLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 1
        headerText.translatesAutoresizingMaskIntoConstraints = false

        let pin = GlassIconButton(
            symbol: "pin",
            accessibilityLabel: loc.s("fillin.pin"),
            diameter: 28,
            target: self,
            action: #selector(togglePinTapped)
        )
        pin.toolTip = loc.s("fillin.pin")
        pinButton = pin

        body.addSubview(badge)
        body.addSubview(headerText)
        body.addSubview(pin)

        // Optional inline "Draft restored" or "Remembered values" banner
        let banner: FillInDraftBannerView?
        if restoredDraft != nil {
            let draft = makeDraftBanner()
            draftBanner = draft
            banner = draft
        } else if hadRememberedValues {
            let remembered = makeRememberedBanner()
            rememberedBanner = remembered
            banner = remembered
        } else {
            banner = nil
        }
        if let banner {
            body.addSubview(banner)
        }

        let headerHairline = DevTypeTheme.makeHairline()
        if showsPreview {
            body.addSubview(headerHairline)
        }

        // Field stack. Valid snippets can contain many fill-ins and multiline rows are taller
        // than single-line rows, so the form body scrolls independently while its title and
        // Insert/Cancel actions remain reachable.
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        fieldsStack = stack

        for field in fields {
            let baseline = canonicalDefaultValue(for: field)
            defaultValues[field.id] = baseline
            let initialValue = restoredDraft?[field.id] ?? rememberedValues?[field.id] ?? baseline
            initialValues[field.id] = initialValue
            values[field.id] = initialValue
            let fieldView = makeFieldView(field, initialValue: initialValue)
            fieldContainers[field.id] = fieldView
            stack.addArrangedSubview(fieldView)
            fieldView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        updateConditionalFieldVisibility(resize: false)
        // §4: name the form container; each control inside is labelled below.
        stack.setAccessibilityRole(NSAccessibility.Role.group)
        stack.setAccessibilityLabel(loc.s("ax.fillin.form"))

        // Optional right-hand live preview pane.
        let verticalDivider = HairlineView(axis: .vertical)
        verticalDivider.identifier = NSUserInterfaceItemIdentifier("fillin.verticalDivider")

        let errorIcon = NSImageView()
        errorIcon.translatesAutoresizingMaskIntoConstraints = false
        errorIcon.image = DevTypeTheme.tintedSymbol(
            "exclamationmark.triangle.fill",
            size: 12,
            weight: .semibold,
            color: DevTypeTheme.statusOrange
        )
        errorIcon.identifier = NSUserInterfaceItemIdentifier("fillin.previewErrorIcon")
        errorIcon.isHidden = true
        errorIcon.dtSetAccessibilityElement(false)
        previewErrorIcon = errorIcon

        let previewCaption = DevTypeTheme.makeLabel(
            loc.s("fillin.preview"),
            style: .caption2, weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        previewCaption.translatesAutoresizingMaskIntoConstraints = false
        previewCaption.dtSetAccessibilityElement(false)

        let previewHeaderRow = NSStackView(views: [errorIcon, previewCaption])
        previewHeaderRow.orientation = .horizontal
        previewHeaderRow.alignment = .centerY
        previewHeaderRow.spacing = 5
        previewHeaderRow.translatesAutoresizingMaskIntoConstraints = false

        let previewBox = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.identifier = NSUserInterfaceItemIdentifier("fillin.previewBox")
        self.previewBox = previewBox

        // Footer divider, inline keyboard hints, and action buttons
        let hairline = DevTypeTheme.makeHairline()
        footer.addSubview(hairline)

        let hintsRow = makeFooterHintsRow()
        footer.addSubview(hintsRow)

        let cancel = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancel.keyEquivalent = "\u{1b}"
        cancelButton = cancel

        let insert = CapsuleButton(
            title: loc.s("fillin.insert"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(submitTapped)
        )
        insert.keyEquivalent = "\r"
        insertButton = insert

        footer.addSubview(cancel)
        footer.addSubview(insert)

        var constraints: [NSLayoutConstraint] = [
            sheetScrollContainer.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScrollContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScrollContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScrollContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            badge.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: body.topAnchor, constant: 18),
            headerText.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerText.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerText.trailingAnchor.constraint(lessThanOrEqualTo: pin.leadingAnchor, constant: -10),

            pin.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
            pin.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            hairline.topAnchor.constraint(equalTo: footer.topAnchor),
            hairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),

            hintsRow.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 9),
            hintsRow.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 20),
            hintsRow.trailingAnchor.constraint(lessThanOrEqualTo: footer.trailingAnchor, constant: -20),

            cancel.topAnchor.constraint(equalTo: hintsRow.bottomAnchor, constant: 9),
            cancel.trailingAnchor.constraint(equalTo: insert.leadingAnchor, constant: -10),
            cancel.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),
            insert.topAnchor.constraint(equalTo: hintsRow.bottomAnchor, constant: 9),
            insert.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
            insert.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16)
        ]

        if showsPreview {
            let document = FlippedView()
            document.translatesAutoresizingMaskIntoConstraints = false
            document.addSubview(stack)

            let formScroll = NSScrollView()
            formScroll.translatesAutoresizingMaskIntoConstraints = false
            formScroll.hasVerticalScroller = true
            formScroll.autohidesScrollers = true
            formScroll.hasHorizontalScroller = false
            formScroll.borderType = .noBorder
            formScroll.drawsBackground = false
            formScroll.documentView = document
            body.addSubview(formScroll)

            let previewScroll = NSScrollView()
            previewScroll.translatesAutoresizingMaskIntoConstraints = false
            previewScroll.hasVerticalScroller = true
            previewScroll.autohidesScrollers = true
            previewScroll.hasHorizontalScroller = false
            previewScroll.borderType = .noBorder
            previewScroll.drawsBackground = false

            let previewText = NSTextView()
            previewText.isEditable = false
            previewText.isSelectable = true
            previewText.isRichText = true
            previewText.drawsBackground = false
            previewText.backgroundColor = .clear
            previewText.dtBindFont(style: .callout)
            previewText.textColor = DevTypeTheme.textPrimary
            previewText.textContainerInset = NSSize(width: 10, height: 10)
            previewText.minSize = NSSize(width: 0, height: 0)
            previewText.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            previewText.isVerticallyResizable = true
            previewText.isHorizontallyResizable = false
            previewText.autoresizingMask = [.width]
            previewText.textContainer?.containerSize = NSSize(
                width: 310,
                height: CGFloat.greatestFiniteMagnitude
            )
            previewText.textContainer?.widthTracksTextView = true
            previewText.setAccessibilityLabel(loc.s("ax.fillin.preview"))
            previewScroll.documentView = previewText
            previewTextView = previewText

            previewBox.addSubview(previewScroll)
            body.addSubview(verticalDivider)
            body.addSubview(previewHeaderRow)
            body.addSubview(previewBox)

            let bodyFillHeight = body.heightAnchor.constraint(
                greaterThanOrEqualTo: sheetScrollContainer.scrollView.contentView.heightAnchor
            )
            bodyFillHeight.priority = .defaultHigh

            let topToHeader = formScroll.topAnchor.constraint(equalTo: headerHairline.bottomAnchor, constant: 14)
            formScrollTopToHeader = topToHeader

            if let banner {
                let topToBanner = formScroll.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: 10)
                formScrollTopToBanner = topToBanner
                constraints.append(contentsOf: [
                    banner.topAnchor.constraint(equalTo: headerHairline.bottomAnchor, constant: 14),
                    banner.leadingAnchor.constraint(equalTo: formScroll.leadingAnchor),
                    banner.trailingAnchor.constraint(equalTo: formScroll.trailingAnchor),
                    topToBanner
                ])
            } else {
                constraints.append(topToHeader)
            }

            constraints.append(contentsOf: [
                bodyFillHeight,

                document.widthAnchor.constraint(equalTo: formScroll.contentView.widthAnchor),
                stack.topAnchor.constraint(equalTo: document.topAnchor),
                stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),

                headerHairline.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
                headerHairline.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
                headerHairline.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),

                formScroll.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
                formScroll.widthAnchor.constraint(equalTo: body.widthAnchor, multiplier: 0.45),
                formScroll.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -12),
                formScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),

                verticalDivider.topAnchor.constraint(equalTo: headerHairline.bottomAnchor),
                verticalDivider.bottomAnchor.constraint(equalTo: body.bottomAnchor),
                verticalDivider.leadingAnchor.constraint(equalTo: formScroll.trailingAnchor, constant: 16),

                previewHeaderRow.topAnchor.constraint(equalTo: headerHairline.bottomAnchor, constant: 14),
                previewHeaderRow.leadingAnchor.constraint(equalTo: verticalDivider.trailingAnchor, constant: 18),
                previewHeaderRow.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -20),

                previewBox.topAnchor.constraint(equalTo: previewHeaderRow.bottomAnchor, constant: 8),
                previewBox.leadingAnchor.constraint(equalTo: previewHeaderRow.leadingAnchor),
                previewBox.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
                previewBox.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -12),

                previewScroll.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 2),
                previewScroll.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 2),
                previewScroll.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -2),
                previewScroll.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -2)
            ])
        } else {
            body.addSubview(stack)
            let topToHeader = stack.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 16)
            formScrollTopToHeader = topToHeader

            if let banner {
                let topToBanner = stack.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: 10)
                formScrollTopToBanner = topToBanner
                constraints.append(contentsOf: [
                    banner.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 12),
                    banner.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
                    banner.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
                    topToBanner
                ])
            } else {
                constraints.append(topToHeader)
            }

            constraints.append(contentsOf: [
                stack.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
                stack.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -12)
            ])
        }

        NSLayoutConstraint.activate(constraints)
        // Explicit Tab key-view loop across form controls, footer actions, pin and draft clear.
        rebuildKeyViewLoop()
        ThemeEngine.shared.register(self, applyImmediately: false)

        view = glass
        refreshPreview()
    }

    func focusFirstField() {
        if let target = preferredInitialFocusView {
            if let fieldID = controlFieldIDs[ObjectIdentifier(target)] {
                activeFieldID = fieldID
            }
            _ = focusInitialControl()
            refreshPreview()
        }
    }

    func submitFromKeyboard() {
        submitTapped()
    }

    func cancelFromKeyboard() {
        cancelTapped()
    }

    @objc private func submitTapped() { onSubmit(collectValues()) }
    @objc private func cancelTapped() { onCancel() }

    @objc private func togglePinTapped() {
        isPinned.toggle()
        let label = loc.s(isPinned ? "fillin.unpin" : "fillin.pin")
        pinButton?.update(
            symbol: isPinned ? "pin.fill" : "pin",
            tint: isPinned ? DevTypeTheme.accentBright : DevTypeTheme.textPrimary,
            active: isPinned,
            accessibilityLabel: label
        )
        pinButton?.toolTip = label
        pinButton?.state = isPinned ? .on : .off
    }

    @objc func clearDraftTapped() {
        onClearDraft()
        for field in fields {
            let baseline = defaultValues[field.id] ?? canonicalDefaultValue(for: field)
            values[field.id] = baseline
            initialValues[field.id] = baseline
            applyControlValue(baseline, for: field)
            updateResetButtonVisibility(for: field.id)
        }
        updateConditionalFieldVisibility(resize: true)
        if let banner = draftBanner, !banner.isHidden {
            formScrollTopToBanner?.isActive = false
            formScrollTopToHeader?.isActive = true
            setViewVisibility(banner, isHidden: true)
            view.needsLayout = true
            sizeLock?.recalculateSize()
        }
        refreshPreview()
        announceImmediate(loc.s("ax.announce.fillin.draftCleared"), deduplicate: false)
    }

    @objc func clearRememberedTapped() {
        onClearRemembered()
        for field in fields where field.rememberLastValue || rememberedValues?[field.id] != nil {
            let baseline = defaultValues[field.id] ?? canonicalDefaultValue(for: field)
            values[field.id] = baseline
            initialValues[field.id] = baseline
            applyControlValue(baseline, for: field)
            updateResetButtonVisibility(for: field.id)
        }
        updateConditionalFieldVisibility(resize: true)
        if let banner = rememberedBanner, !banner.isHidden {
            formScrollTopToBanner?.isActive = false
            formScrollTopToHeader?.isActive = true
            setViewVisibility(banner, isHidden: true)
            view.needsLayout = true
            sizeLock?.recalculateSize()
        }
        refreshPreview()
        announceImmediate(loc.s("ax.announce.fillin.rememberedCleared"), deduplicate: false)
    }

    @discardableResult
    private func applyControlValue(_ value: String, for field: FillField) -> NSView? {
        switch field.kind {
        case .text:
            textFields[field.id]?.stringValue = value
            return textFields[field.id]
        case .area:
            textViews[field.id]?.string = value
            return textViews[field.id]
        case .popup(let options), .conditional(let options):
            if let popup = popups[field.id] {
                if let idx = options.firstIndex(of: value) {
                    popup.selectItem(at: idx)
                } else if !options.isEmpty {
                    popup.selectItem(at: 0)
                }
                return popup
            }
            return nil
        case .date(let format):
            let resolvedDate = DateFormatLibrary.parseFillDateString(value, format: format)
                ?? DateFormatLibrary.resolveFillDate(defaultSpec: field.rawDefaultValue, format: format)
            datePickers[field.id]?.dateValue = resolvedDate
            calendarDatePickers[field.id]?.dateValue = resolvedDate
            return datePickers[field.id]
        case .part:
            toggles[field.id]?.state = (value.lowercased() != "no") ? .on : .off
            return toggles[field.id]
        }
    }

    @objc func resetFieldTapped(_ sender: NSButton) {
        let fieldID = sender.tag
        guard let field = fields.first(where: { $0.id == fieldID }),
              let baseline = defaultValues[fieldID] else { return }
        values[fieldID] = baseline
        let targetControl = applyControlValue(baseline, for: field)
        activeFieldID = fieldID
        updateResetButtonVisibility(for: fieldID)
        switch field.kind {
        case .popup, .conditional, .part:
            updateConditionalFieldVisibility(resize: true)
        case .text, .area, .date:
            break
        }
        if let targetControl, isViewLoaded {
            view.window?.makeFirstResponder(targetControl)
        }
        refreshPreview()
        let announcementKey = field.hasDynamicDefault
            ? "ax.announce.fillin.fieldReset"
            : "ax.announce.fillin.fieldResetDefault"
        announceImmediate(loc.s(announcementKey, field.name), deduplicate: false)
    }

    private func updateResetButtonVisibility(for fieldID: Int) {
        guard let button = resetButtons[fieldID],
              let baseline = defaultValues[fieldID] else { return }
        let current: String
        if let textField = textFields[fieldID] {
            current = textField.stringValue
        } else if let textView = textViews[fieldID] {
            current = textView.string
        } else if let popup = popups[fieldID] {
            current = popup.titleOfSelectedItem ?? ""
        } else if let toggle = toggles[fieldID] {
            current = toggle.state == .on ? "yes" : "no"
        } else if let datePicker = datePickers[fieldID], let format = dateFormats[fieldID] {
            current = DateFormatLibrary.formatFillDate(datePicker.dateValue, format: format)
        } else {
            return
        }
        let shouldHide = current == baseline
        guard button.isHidden != shouldHide else { return }
        setViewVisibility(button, isHidden: shouldHide)
        rebuildKeyViewLoop()
    }

    @objc private func popupChanged(_ sender: NSPopUpButton) {
        activeFieldID = sender.tag
        updateResetButtonVisibility(for: sender.tag)
        updateConditionalFieldVisibility(resize: true)
        refreshPreview()
    }

    @objc private func toggleChanged(_ sender: NSSwitch) {
        activeFieldID = sender.tag
        updateResetButtonVisibility(for: sender.tag)
        updateConditionalFieldVisibility(resize: true)
        refreshPreview()
    }

    @objc func datePickerChanged(_ sender: NSDatePicker) {
        let fieldID = sender.tag
        guard let format = dateFormats[fieldID] else { return }
        let picked = sender.dateValue
        if let primary = datePickers[fieldID], primary !== sender {
            primary.dateValue = picked
        }
        if let calendar = calendarDatePickers[fieldID], calendar !== sender {
            calendar.dateValue = picked
        }
        values[fieldID] = DateFormatLibrary.formatFillDate(picked, format: format)
        activeFieldID = fieldID
        updateResetButtonVisibility(for: fieldID)
        refreshPreview()
    }

    func updateConditionalFieldVisibility(resize: Bool) {
        let currentValues = collectValues()
        var visibilityChanged = false
        var focusedContainerHidden: NSView?
        let focusedView: NSView? = if isViewLoaded, let window = view.window {
            AccessiblePanelController.resolvedFocusedView(in: window)
        } else {
            nil
        }

        for field in fields {
            guard let container = fieldContainers[field.id] else { continue }
            let shouldBeHidden = !field.isVisible(for: currentValues, defaults: defaultValues)
            guard container.isHidden != shouldBeHidden else { continue }
            if shouldBeHidden, let focusedView,
               focusedView === container || focusedView.isDescendant(of: container) {
                focusedContainerHidden = container
            }
            container.isHidden = shouldBeHidden
            visibilityChanged = true
        }

        if let activeID = activeFieldID, fieldContainers[activeID]?.isHidden == true {
            activeFieldID = fields.first(where: { fieldContainers[$0.id]?.isHidden == false })?.id
        }

        guard visibilityChanged else { return }

        let active = rebuildKeyViewLoop()
        if let departed = focusedContainerHidden, isViewLoaded, let window = view.window {
            let fallback: NSView?
            if let preferred = preferredInitialFocusView,
               preferred !== departed,
               !preferred.isDescendant(of: departed),
               active.contains(where: { $0 === preferred }) {
                fallback = preferred
            } else {
                fallback = active.first { $0 !== departed && !$0.isDescendant(of: departed) }
            }
            if let fallback, window.makeFirstResponder(fallback) {
                didRescueFocus(to: fallback)
            }
        }
        fieldsStack?.needsLayout = true
        // `loadView` applies the initial visibility before it assigns `view`; reading `view`
        // there would call `loadView` again and recurse until the stack overflows.
        if isViewLoaded {
            view.needsLayout = true
        }
        if resize {
            sizeLock?.recalculateSize()
        }
    }

    // MARK: - Live change delegates

    func controlTextDidBeginEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField {
            activeFieldID = field.tag
            refreshPreview()
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField {
            activeFieldID = field.tag
            updateResetButtonVisibility(for: field.tag)
        }
        refreshPreview()
    }

    func textDidBeginEditing(_ notification: Notification) {
        if let textView = notification.object as? NSTextView,
           let id = textViews.first(where: { $0.value === textView })?.key {
            activeFieldID = id
            refreshPreview()
        }
    }

    func textDidChange(_ notification: Notification) {
        if let textView = notification.object as? NSTextView,
           let id = textViews.first(where: { $0.value === textView })?.key {
            activeFieldID = id
            updateResetButtonVisibility(for: id)
        }
        refreshPreview()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(commandSelector, in: textView)
    }

    private func refreshPreview() {
        guard let previewProvider, let previewTextView else { return }
        let result = previewProvider(collectValues())
        let displayText = result.failure?.message ?? result.text
        let hasFailure = result.failure != nil

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4

        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(.callout),
            .foregroundColor: hasFailure ? DevTypeTheme.statusOrange : DevTypeTheme.textPrimary,
            .paragraphStyle: paragraph
        ]
        let attributed = NSMutableAttributedString(string: displayText, attributes: baseAttributes)

        if !hasFailure, let activeID = activeFieldID, let ranges = result.fieldRanges[activeID] {
            let totalLength = attributed.length
            let highlightAttributes: [NSAttributedString.Key: Any] = [
                .backgroundColor: DevTypeTheme.accent.withAlphaComponent(0.22),
                .foregroundColor: DevTypeTheme.accentBright,
                .font: DevTypeTheme.font(.callout, .medium)
            ]
            for range in ranges {
                guard range.location >= 0, range.length > 0, range.location + range.length <= totalLength else {
                    continue
                }
                attributed.addAttributes(highlightAttributes, range: range)
            }
        }

        previewTextView.textStorage?.setAttributedString(attributed)
        previewErrorIcon?.isHidden = !hasFailure

        if let failure = result.failure {
            if lastPreviewFailureMessage != failure.message {
                lastPreviewFailureMessage = failure.message
                previewBox?.borderColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.65) }
                previewBox?.applyTheme(ThemeEngine.shared.snapshot)
            }
            announceImmediate(failure.message, priority: .high, deduplicate: true)
        } else if lastPreviewFailureMessage != nil {
            lastPreviewFailureMessage = nil
            previewBox?.borderColorProvider = { DevTypeTheme.hairline }
            previewBox?.applyTheme(ThemeEngine.shared.snapshot)
            announcementCoordinator.reset(clearHistory: true)
        }
    }

    func collectValues() -> [Int: String] {
        var out = values
        for (id, field) in textFields { out[id] = field.stringValue }
        for (id, view) in textViews { out[id] = view.string }
        for (id, popup) in popups { out[id] = popup.titleOfSelectedItem ?? "" }
        for (id, toggle) in toggles { out[id] = toggle.state == .on ? "yes" : "no" }
        for (id, picker) in datePickers {
            if let format = dateFormats[id] {
                out[id] = DateFormatLibrary.formatFillDate(picker.dateValue, format: format)
            }
        }
        return out
    }

    private func canonicalDefaultValue(for field: FillField) -> String {
        switch field.kind {
        case .text, .area:
            return field.defaultValue
        case .popup(let options), .conditional(let options):
            if !field.defaultValue.isEmpty, options.contains(field.defaultValue) {
                return field.defaultValue
            }
            return options.first ?? ""
        case .date(let format):
            if !field.defaultValue.isEmpty {
                return field.defaultValue
            }
            let date = DateFormatLibrary.resolveFillDate(defaultSpec: field.rawDefaultValue, format: format)
            return DateFormatLibrary.formatFillDate(date, format: format)
        case .part:
            return (field.defaultValue.lowercased() != "no") ? "yes" : "no"
        }
    }

    private func makeDraftBanner() -> FillInDraftBannerView {
        let banner = FillInDraftBannerView()
        banner.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.tintedSymbol(
            "clock.arrow.circlepath",
            size: 12,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )
        icon.dtSetAccessibilityElement(false)

        let label = DevTypeTheme.makeLabel(
            loc.s("fillin.draft.restored"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let clear = DevTypeTheme.makeButton(
            title: loc.s("common.clear"),
            target: self,
            action: #selector(clearDraftTapped),
            style: .caption2,
            weight: .semibold
        )
        clear.translatesAutoresizingMaskIntoConstraints = false
        clear.bezelStyle = .rounded
        clear.controlSize = .small
        clear.setContentHuggingPriority(.required, for: .horizontal)
        clear.setContentCompressionResistancePriority(.required, for: .horizontal)
        clearDraftButton = clear

        banner.addSubview(icon)
        banner.addSubview(label)
        banner.addSubview(clear)

        NSLayoutConstraint.activate([
            banner.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            icon.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.topAnchor.constraint(greaterThanOrEqualTo: banner.topAnchor, constant: 6),
            label.bottomAnchor.constraint(lessThanOrEqualTo: banner.bottomAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: clear.leadingAnchor, constant: -8),
            clear.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -8),
            clear.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            clear.topAnchor.constraint(greaterThanOrEqualTo: banner.topAnchor, constant: 4),
            clear.bottomAnchor.constraint(lessThanOrEqualTo: banner.bottomAnchor, constant: -4)
        ])
        return banner
    }

    private func makeRememberedBanner() -> FillInDraftBannerView {
        let banner = FillInDraftBannerView()
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.identifier = NSUserInterfaceItemIdentifier("fillin.rememberedBanner")

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.tintedSymbol(
            "clock.arrow.circlepath",
            size: 12,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )
        icon.dtSetAccessibilityElement(false)

        let label = DevTypeTheme.makeLabel(
            loc.s("fillin.remembered.applied"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let clear = DevTypeTheme.makeButton(
            title: loc.s("fillin.remembered.clear"),
            target: self,
            action: #selector(clearRememberedTapped),
            style: .caption2,
            weight: .semibold
        )
        clear.translatesAutoresizingMaskIntoConstraints = false
        clear.bezelStyle = .rounded
        clear.controlSize = .small
        clear.setContentHuggingPriority(.required, for: .horizontal)
        clear.setContentCompressionResistancePriority(.required, for: .horizontal)
        clear.setAccessibilityLabel(loc.s("ax.fillin.clearRemembered"))
        clear.identifier = NSUserInterfaceItemIdentifier("fillin.clearRememberedButton")
        clearRememberedButton = clear

        banner.addSubview(icon)
        banner.addSubview(label)
        banner.addSubview(clear)

        NSLayoutConstraint.activate([
            banner.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            icon.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.topAnchor.constraint(greaterThanOrEqualTo: banner.topAnchor, constant: 6),
            label.bottomAnchor.constraint(lessThanOrEqualTo: banner.bottomAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: clear.leadingAnchor, constant: -8),
            clear.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -8),
            clear.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            clear.topAnchor.constraint(greaterThanOrEqualTo: banner.topAnchor, constant: 4),
            clear.bottomAnchor.constraint(lessThanOrEqualTo: banner.bottomAnchor, constant: -4)
        ])
        return banner
    }

    private func makeFooterHintsRow() -> NSStackView {
        var views: [NSView] = [
            KeyCapView("⌘↩"),
            DevTypeTheme.makeLabel(
                loc.s("fillin.insert"),
                style: .micro, weight: .medium,
                color: DevTypeTheme.textTertiary
            )
        ]
        if fields.contains(where: { $0.kind == .area }) {
            views.append(KeyCapView("↩"))
            views.append(
                DevTypeTheme.makeLabel(
                    loc.s("fillin.hint.newline"),
                    style: .micro, weight: .medium,
                    color: DevTypeTheme.textTertiary
                )
            )
        }
        views.append(KeyCapView("esc"))
        views.append(
            DevTypeTheme.makeLabel(
                loc.s("common.cancel"),
                style: .micro, weight: .medium,
                color: DevTypeTheme.textTertiary
            )
        )

        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func makeFieldView(_ field: FillField, initialValue: String) -> NSView {
        let container = NSStackView()
        container.orientation = .vertical
        container.spacing = 5
        container.alignment = .leading
        container.translatesAutoresizingMaskIntoConstraints = false

        var fieldResetButton: GlassIconButton?
        let isRemembered = rememberedValues?[field.id] != nil
        let isDateField: Bool
        if case .date = field.kind {
            isDateField = true
        } else {
            isDateField = false
        }
        let showsReset = field.hasDynamicDefault || isRemembered || isDateField

        func makeResetButton() -> GlassIconButton {
            let accessibilityLabel = field.hasDynamicDefault
                ? loc.s("ax.fillin.resetField", field.name)
                : loc.s("ax.fillin.resetRememberedField", field.name)
            let reset = GlassIconButton(
                symbol: "arrow.counterclockwise",
                accessibilityLabel: accessibilityLabel,
                diameter: 20,
                target: self,
                action: #selector(resetFieldTapped(_:))
            )
            reset.tag = field.id
            reset.toolTip = field.hasDynamicDefault
                ? loc.s("fillin.resetField.tooltip", field.rawDefaultValue)
                : loc.s("fillin.resetRememberedField.tooltip")
            reset.identifier = NSUserInterfaceItemIdentifier("fillin.resetFieldButton.\(field.id)")
            reset.isHidden = initialValue == defaultValues[field.id]
            resetButtons[field.id] = reset
            controlFieldIDs[ObjectIdentifier(reset)] = field.id
            return reset
        }

        if field.kind != .part {
            let caption = DevTypeTheme.makeLabel(
                field.name,
                style: .caption2, weight: .semibold,
                color: DevTypeTheme.textSecondary
            )
            // §4: the caption is a sibling view of the control, so it is decoration
            // for AX purposes — every control below carries `field.name` itself.
            caption.dtSetAccessibilityElement(false)
            // Snippet-authored, so unbounded: it truncates inside the form instead of pushing the
            // scrolled document — and with it the panel — wider.
            caption.lineBreakMode = .byTruncatingTail
            caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            if showsReset {
                let headerRow = NSView()
                headerRow.translatesAutoresizingMaskIntoConstraints = false

                var indicators: [NSView] = []
                if field.hasDynamicDefault {
                    let indicator = NSImageView()
                    indicator.translatesAutoresizingMaskIntoConstraints = false
                    indicator.image = DevTypeTheme.tintedSymbol(
                        "sparkles",
                        size: 11,
                        weight: .medium,
                        color: DevTypeTheme.accentBright
                    )
                    indicator.toolTip = loc.s("fillin.dynamicDefault.tooltip", field.rawDefaultValue)
                    indicator.identifier = NSUserInterfaceItemIdentifier("fillin.dynamicDefaultIndicator.\(field.id)")
                    indicator.dtSetAccessibilityElement(false)
                    indicator.setContentHuggingPriority(.required, for: .horizontal)
                    indicator.setContentCompressionResistancePriority(.required, for: .horizontal)
                    indicators.append(indicator)
                }
                if isRemembered {
                    let rememberedIndicator = NSImageView()
                    rememberedIndicator.translatesAutoresizingMaskIntoConstraints = false
                    rememberedIndicator.image = DevTypeTheme.tintedSymbol(
                        "clock.arrow.circlepath",
                        size: 11,
                        weight: .medium,
                        color: DevTypeTheme.accentBright
                    )
                    rememberedIndicator.toolTip = loc.s("fillin.remembered.tooltip")
                    rememberedIndicator.identifier = NSUserInterfaceItemIdentifier("fillin.rememberedIndicator.\(field.id)")
                    rememberedIndicator.dtSetAccessibilityElement(false)
                    rememberedIndicator.setContentHuggingPriority(.required, for: .horizontal)
                    rememberedIndicator.setContentCompressionResistancePriority(.required, for: .horizontal)
                    indicators.append(rememberedIndicator)
                }

                let indicatorStack = NSStackView(views: indicators)
                indicatorStack.orientation = .horizontal
                indicatorStack.alignment = .centerY
                indicatorStack.spacing = 4
                indicatorStack.translatesAutoresizingMaskIntoConstraints = false
                indicatorStack.setContentHuggingPriority(.required, for: .horizontal)
                indicatorStack.setContentCompressionResistancePriority(.required, for: .horizontal)

                let reset = makeResetButton()
                fieldResetButton = reset

                headerRow.addSubview(caption)
                headerRow.addSubview(indicatorStack)
                headerRow.addSubview(reset)
                NSLayoutConstraint.activate([
                    headerRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
                    caption.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
                    caption.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
                    indicatorStack.leadingAnchor.constraint(equalTo: caption.trailingAnchor, constant: 4),
                    indicatorStack.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
                    indicatorStack.trailingAnchor.constraint(lessThanOrEqualTo: reset.leadingAnchor, constant: -6),
                    reset.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
                    reset.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
                    reset.topAnchor.constraint(greaterThanOrEqualTo: headerRow.topAnchor),
                    reset.bottomAnchor.constraint(lessThanOrEqualTo: headerRow.bottomAnchor)
                ])
                container.addArrangedSubview(headerRow)
                headerRow.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
            } else {
                container.addArrangedSubview(caption)
            }
        }

        switch field.kind {
        case .text:
            let input = GlassTextField()
            input.stringValue = initialValue
            input.tag = field.id
            input.delegate = self
            input.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }
            input.setAccessibilityLabel(field.name)
            if field.hasDynamicDefault {
                input.setAccessibilityHelp(loc.s("fillin.dynamicDefault.tooltip", field.rawDefaultValue))
            }
            textFields[field.id] = input
            controlFieldIDs[ObjectIdentifier(input)] = field.id
            orderedControls.append(input)
            if let fieldResetButton {
                orderedControls.append(fieldResetButton)
            }
            container.addArrangedSubview(input)
            input.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        case .area:
            let editorContainer = ThemedSurfaceView(
                background: { DevTypeTheme.editorWellBackground },
                border: { DevTypeTheme.hairline },
                borderWidth: 1,
                cornerRadius: 10,
                observesDisplayOptions: true
            )
            editorContainer.translatesAutoresizingMaskIntoConstraints = false

            let scroll = NSScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.hasVerticalScroller = true
            scroll.borderType = .noBorder
            scroll.drawsBackground = false

            let text = FocusObservableTextView()
            text.string = initialValue
            text.isRichText = false
            text.dtBindFont(style: .callout)
            text.textColor = DevTypeTheme.textPrimary
            text.backgroundColor = .clear
            text.insertionPointColor = DevTypeTheme.accentBright
            text.textContainerInset = NSSize(width: 6, height: 5)
            text.delegate = self
            text.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }
            // A document view has to be told to follow its viewport; a scroll view will not
            // size it. Without this the field keeps whatever width AppKit gave it when the
            // scroll view was first tiled — which in the AI preview panel, built the same
            // way, was zero on the shipped build, leaving the text with nowhere to draw.
            text.minSize = NSSize(width: 0, height: 0)
            text.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            text.isVerticallyResizable = true
            text.isHorizontallyResizable = false
            text.autoresizingMask = [.width]
            text.textContainer?.containerSize = NSSize(
                width: 314,
                height: CGFloat.greatestFiniteMagnitude
            )
            text.textContainer?.widthTracksTextView = true
            // §4: an unlabelled NSTextView announces only "text entry area".
            text.setAccessibilityLabel(field.name)
            if field.hasDynamicDefault {
                text.setAccessibilityHelp(loc.s("fillin.dynamicDefault.tooltip", field.rawDefaultValue))
            }
            scroll.documentView = text
            textViews[field.id] = text
            controlFieldIDs[ObjectIdentifier(text)] = field.id
            orderedControls.append(text)
            if let fieldResetButton {
                orderedControls.append(fieldResetButton)
            }

            editorContainer.addSubview(scroll)
            let areaHeight = editorContainer.heightAnchor.constraint(
                equalToConstant: ThemeEngine.shared.snapshot.scaled(88)
            )
            areaHeightConstraints.append(areaHeight)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: editorContainer.topAnchor, constant: 3),
                scroll.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor, constant: 3),
                scroll.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor, constant: -3),
                scroll.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor, constant: -3),
                // The 3 pt chrome inset on each edge leaves an 82 pt text viewport at 1.0x.
                areaHeight
            ])
            container.addArrangedSubview(editorContainer)
            editorContainer.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        case .popup(let options), .conditional(let options):
            let popup = FocusObservablePopUpButton()
            popup.translatesAutoresizingMaskIntoConstraints = false
            popup.addItems(withTitles: options)
            if !initialValue.isEmpty, let idx = options.firstIndex(of: initialValue) {
                popup.selectItem(at: idx)
            } else if !field.defaultValue.isEmpty, let idx = options.firstIndex(of: field.defaultValue) {
                popup.selectItem(at: idx)
            }
            popup.tag = field.id
            popup.target = self
            popup.action = #selector(popupChanged(_:))
            popup.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }
            popup.lineBreakMode = .byTruncatingTail
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            popup.setAccessibilityLabel(field.name)
            popups[field.id] = popup
            controlFieldIDs[ObjectIdentifier(popup)] = field.id
            orderedControls.append(popup)
            if let fieldResetButton {
                orderedControls.append(fieldResetButton)
            }
            container.addArrangedSubview(popup)
            popup.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        case .date(let format):
            dateFormats[field.id] = format
            let initialDate = DateFormatLibrary.parseFillDateString(initialValue, format: format)
                ?? DateFormatLibrary.resolveFillDate(defaultSpec: field.rawDefaultValue, format: format)
            let elements: NSDatePicker.ElementFlags = DateFormatLibrary.includesTimeComponent(format: format)
                ? [.yearMonthDay, .hourMinute]
                : [.yearMonthDay]

            let picker = FocusObservableDatePicker()
            picker.translatesAutoresizingMaskIntoConstraints = false
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerMode = .single
            picker.datePickerElements = elements
            picker.dateValue = initialDate
            picker.tag = field.id
            picker.target = self
            picker.action = #selector(datePickerChanged(_:))
            picker.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }
            picker.setAccessibilityLabel(field.name)
            picker.identifier = NSUserInterfaceItemIdentifier("fillin.datePicker.\(field.id)")
            if field.hasDynamicDefault {
                picker.setAccessibilityHelp(loc.s("fillin.dynamicDefault.tooltip", field.rawDefaultValue))
            }

            let calendarPicker = FocusObservableDatePicker()
            calendarPicker.translatesAutoresizingMaskIntoConstraints = false
            calendarPicker.datePickerStyle = .clockAndCalendar
            calendarPicker.datePickerMode = .single
            calendarPicker.datePickerElements = elements
            calendarPicker.dateValue = initialDate
            calendarPicker.tag = field.id
            calendarPicker.target = self
            calendarPicker.action = #selector(datePickerChanged(_:))
            calendarPicker.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }
            calendarPicker.setAccessibilityLabel(loc.s("ax.fillin.calendarPicker", field.name))
            calendarPicker.identifier = NSUserInterfaceItemIdentifier("fillin.calendarPicker.\(field.id)")

            let calendarCard = ThemedSurfaceView(
                background: { DevTypeTheme.editorWellBackground },
                border: { DevTypeTheme.hairline },
                borderWidth: 1,
                cornerRadius: 10,
                observesDisplayOptions: true
            )
            calendarCard.translatesAutoresizingMaskIntoConstraints = false
            calendarCard.addSubview(calendarPicker)
            NSLayoutConstraint.activate([
                calendarPicker.topAnchor.constraint(equalTo: calendarCard.topAnchor, constant: 6),
                calendarPicker.bottomAnchor.constraint(equalTo: calendarCard.bottomAnchor, constant: -6),
                calendarPicker.leadingAnchor.constraint(greaterThanOrEqualTo: calendarCard.leadingAnchor, constant: 8),
                calendarPicker.trailingAnchor.constraint(lessThanOrEqualTo: calendarCard.trailingAnchor, constant: -8),
                calendarPicker.centerXAnchor.constraint(equalTo: calendarCard.centerXAnchor)
            ])

            values[field.id] = DateFormatLibrary.formatFillDate(initialDate, format: format)
            datePickers[field.id] = picker
            calendarDatePickers[field.id] = calendarPicker
            controlFieldIDs[ObjectIdentifier(picker)] = field.id
            controlFieldIDs[ObjectIdentifier(calendarPicker)] = field.id
            orderedControls.append(picker)
            orderedControls.append(calendarPicker)
            if let fieldResetButton {
                orderedControls.append(fieldResetButton)
            }
            container.addArrangedSubview(picker)
            container.addArrangedSubview(calendarCard)
            calendarCard.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        case .part:
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false

            let toggle = FocusObservableSwitch()
            toggle.translatesAutoresizingMaskIntoConstraints = false
            toggle.controlSize = .small
            toggle.state = (initialValue.lowercased() != "no") ? .on : .off
            toggle.tag = field.id
            toggle.target = self
            toggle.action = #selector(toggleChanged(_:))
            toggle.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }

            let label = DevTypeTheme.makeLabel(
                loc.s("fillin.include", field.name),
                style: .footnote, weight: .medium,
                color: DevTypeTheme.textPrimary
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            // §4: NSSwitch carries no title of its own; the label beside it is a
            // separate view that AppKit will not associate automatically.
            toggle.setAccessibilityLabel(loc.s("fillin.include", field.name))
            label.dtSetAccessibilityElement(false)

            row.addSubview(label)
            row.addSubview(toggle)
            var rowConstraints: [NSLayoutConstraint] = [
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 2),
                label.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -2),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                toggle.centerYAnchor.constraint(equalTo: row.centerYAnchor)
            ]
            if isRemembered {
                let rememberedIndicator = NSImageView()
                rememberedIndicator.translatesAutoresizingMaskIntoConstraints = false
                rememberedIndicator.image = DevTypeTheme.tintedSymbol(
                    "clock.arrow.circlepath",
                    size: 11,
                    weight: .medium,
                    color: DevTypeTheme.accentBright
                )
                rememberedIndicator.toolTip = loc.s("fillin.remembered.tooltip")
                rememberedIndicator.identifier = NSUserInterfaceItemIdentifier("fillin.rememberedIndicator.\(field.id)")
                rememberedIndicator.dtSetAccessibilityElement(false)
                rememberedIndicator.setContentHuggingPriority(.required, for: .horizontal)
                rememberedIndicator.setContentCompressionResistancePriority(.required, for: .horizontal)

                let reset = makeResetButton()
                fieldResetButton = reset

                row.addSubview(rememberedIndicator)
                row.addSubview(reset)
                rowConstraints.append(contentsOf: [
                    rememberedIndicator.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
                    rememberedIndicator.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                    rememberedIndicator.trailingAnchor.constraint(lessThanOrEqualTo: reset.leadingAnchor, constant: -6),
                    reset.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -8),
                    reset.centerYAnchor.constraint(equalTo: row.centerYAnchor)
                ])
            } else {
                rowConstraints.append(
                    label.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10)
                )
            }
            NSLayoutConstraint.activate(rowConstraints)
            toggles[field.id] = toggle
            controlFieldIDs[ObjectIdentifier(toggle)] = field.id
            orderedControls.append(toggle)
            if let fieldResetButton {
                orderedControls.append(fieldResetButton)
            }
            container.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        }
        return container
    }
}
