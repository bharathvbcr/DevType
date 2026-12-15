import AppKit
import ExpanderEngine

/// Reusable Crimson Glass form-sheet scaffold built on `ThemedSheetScrollContainer`,
/// `KeyViewLoopCoordinator`, and `ModalSheetPresenter`.
///
/// Standardizes modal form-sheet chrome across manager workflows:
/// - Scrollable header, optional subtitle, and `formContentView` inside `ThemedSheetScrollContainer`
///   so 1.5x Dynamic Type and compact displays scroll cleanly without overlapping footer controls.
/// - Hairline-separated pinned footer with an optional leading/top accessory view (such as a live
///   summary label) and Cancel (`⎋`) / Primary (`↩`) capsule buttons.
/// - Automatic `KeyViewLoopCoordinator` management appending `[cancelButton, primaryButton]`.
/// - Shared `ModalSheetPresenter` presentation and `presenter.requestCancel(loc:)` routing when the
///   controller conforms to `ModalSheetDirtyStateChecking`.
final class FormModalSheetScaffold {
    let glassView: GlassContainerView
    let scrollContainer = ThemedSheetScrollContainer()
    let headerLabel: NSTextField
    let subtitleLabel: NSTextField?
    let formContentView = NSView()
    let footerHairline: HairlineView
    let footerAccessoryView: NSView?
    let cancelButton: CapsuleButton
    let primaryButton: CapsuleButton
    let buttonStack: NSStackView
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()

    var bodyView: NSView { scrollContainer.bodyView }
    var footerView: NSView { scrollContainer.footerView }

    private weak var preferredInitialFirstResponder: NSView?

    init(
        panelSize: NSSize,
        title: String,
        subtitle: String? = nil,
        tint: NSColor = DevTypeTheme.accent.withAlphaComponent(0.09),
        material: NSVisualEffectView.Material = .popover,
        footerAccessoryView: NSView? = nil,
        cancelButton: CapsuleButton,
        primaryButton: CapsuleButton
    ) {
        self.glassView = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: tint,
            material: material
        )
        self.glassView.frame = NSRect(origin: .zero, size: panelSize)

        self.headerLabel = DevTypeTheme.makeLabel(
            title,
            style: .headline,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        self.headerLabel.translatesAutoresizingMaskIntoConstraints = false

        if let subtitle, !subtitle.isEmpty {
            let label = DevTypeTheme.makeLabel(
                subtitle,
                style: .caption2,
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            label.maximumNumberOfLines = 2
            label.preferredMaxLayoutWidth = panelSize.width - 40
            self.subtitleLabel = label
        } else {
            self.subtitleLabel = nil
        }

        self.formContentView.translatesAutoresizingMaskIntoConstraints = false
        self.footerHairline = DevTypeTheme.makeHairline()
        self.footerAccessoryView = footerAccessoryView

        cancelButton.keyEquivalent = "\u{1b}"
        primaryButton.keyEquivalent = "\r"
        self.cancelButton = cancelButton
        self.primaryButton = primaryButton

        let stack = NSStackView(views: [cancelButton, primaryButton])
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        self.buttonStack = stack

        let root = glassView.contentView
        let body = scrollContainer.bodyView
        let footer = scrollContainer.footerView

        root.addSubview(scrollContainer)
        body.addSubview(headerLabel)
        if let subtitleLabel {
            body.addSubview(subtitleLabel)
        }
        body.addSubview(formContentView)

        footer.addSubview(footerHairline)
        if let footerAccessoryView {
            footerAccessoryView.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(footerAccessoryView)
        }
        footer.addSubview(buttonStack)

        let bodyFillViewportHeight = body.heightAnchor.constraint(
            greaterThanOrEqualTo: scrollContainer.scrollView.contentView.heightAnchor
        )
        bodyFillViewportHeight.priority = .defaultLow

        var constraints: [NSLayoutConstraint] = [
            scrollContainer.topAnchor.constraint(equalTo: root.topAnchor),
            scrollContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bodyFillViewportHeight,

            headerLabel.topAnchor.constraint(equalTo: body.topAnchor, constant: 20),
            headerLabel.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            headerLabel.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            formContentView.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            formContentView.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
            formContentView.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -14),

            footerHairline.topAnchor.constraint(equalTo: footer.topAnchor),
            footerHairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            footerHairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),

            buttonStack.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
            buttonStack.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16)
        ]

        if let subtitleLabel {
            constraints.append(contentsOf: [
                subtitleLabel.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 4),
                subtitleLabel.leadingAnchor.constraint(equalTo: headerLabel.leadingAnchor),
                subtitleLabel.trailingAnchor.constraint(equalTo: headerLabel.trailingAnchor),
                formContentView.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 16)
            ])
        } else {
            constraints.append(
                formContentView.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 16)
            )
        }

        if let footerAccessoryView {
            constraints.append(contentsOf: [
                footerAccessoryView.topAnchor.constraint(equalTo: footerHairline.bottomAnchor, constant: 10),
                footerAccessoryView.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 20),
                footerAccessoryView.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
                buttonStack.topAnchor.constraint(equalTo: footerAccessoryView.bottomAnchor, constant: 10)
            ])
        } else {
            constraints.append(
                buttonStack.topAnchor.constraint(equalTo: footerHairline.bottomAnchor, constant: 12)
            )
        }

        NSLayoutConstraint.activate(constraints)
    }

    /// Replaces the body focus sections, appends `[cancelButton, primaryButton]` as the trailing
    /// footer section, and rebuilds the closed key-view loop.
    @discardableResult
    func updateKeyViewLoop(
        bodySections: [[NSView]],
        in window: NSWindow? = nil,
        preferredInitialFirstResponder: NSView? = nil
    ) -> [NSView] {
        self.preferredInitialFirstResponder = preferredInitialFirstResponder
        let targetWindow = window ?? glassView.window
        return keyViewLoopCoordinator.update(
            sections: bodySections + [[cancelButton, primaryButton]],
            in: targetWindow,
            preferredInitialFirstResponder: preferredInitialFirstResponder
        )
    }

    /// Re-evaluates eligibility for the registered sections (for example, when `primaryButton`
    /// toggles `isEnabled`) and re-links the closed key-view loop.
    @discardableResult
    func refreshKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? glassView.window
        return keyViewLoopCoordinator.apply(
            to: targetWindow,
            preferredInitialFirstResponder: preferredInitialFirstResponder
        )
    }

    /// Routes sheet completion through `presenter`: non-nil results dismiss immediately, while
    /// `nil` (cancel) routes through `presenter.requestCancel(loc:)` when `controller` conforms
    /// to `ModalSheetDirtyStateChecking`, or dismisses directly otherwise.
    static func finish<Result>(
        _ result: Result?,
        controller: AnyObject?,
        presenter: ModalSheetPresenter,
        loc: LocalizationManager = .shared,
        completion: @escaping (Result?) -> Void
    ) {
        if let result {
            presenter.dismiss {
                completion(result)
            }
        } else if controller is ModalSheetDirtyStateChecking {
            presenter.requestCancel(loc: loc) {
                completion(nil)
            }
        } else {
            presenter.dismiss {
                completion(nil)
            }
        }
    }

    /// Presents a borderless `FormKeyablePanel` modal sheet through `presenter`, applying standard
    /// Crimson Glass styling, `keyboardPolicy = .form`, `dtLockContentSize`, keyboard handlers,
    /// key-view loop setup, and dirty-state cancel routing.
    @discardableResult
    static func present<Panel: FormKeyablePanel, Controller: NSViewController, Result>(
        presenter: ModalSheetPresenter,
        panelSize: NSSize,
        from hostWindow: NSWindow?,
        loc: LocalizationManager = .shared,
        makePanel: (NSRect) -> Panel,
        makeController: (_ onFinish: @escaping (Result?) -> Void) -> Controller,
        onSubmit: @escaping (Controller) -> Void,
        onCancel: @escaping (Controller) -> Void,
        configureKeyViewLoop: ((Controller, Panel) -> Void)? = nil,
        initialFocus: ((Controller) -> Void)? = nil,
        teardown: ((Controller) -> Void)? = nil,
        completion: @escaping (Result?) -> Void
    ) -> Bool {
        guard !presenter.isOpen else { return false }
        let panel = makePanel(NSRect(origin: .zero, size: panelSize))
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)

        weak var weakController: Controller?
        let controller = makeController { result in
            Self.finish(
                result,
                controller: weakController,
                presenter: presenter,
                loc: loc,
                completion: completion
            )
        }
        weakController = controller

        panel.contentView = controller.view
        panel.dtLockContentSize(panelSize)
        panel.submitHandler = { [weak controller] in
            guard let controller else { return }
            onSubmit(controller)
        }
        panel.cancelHandler = { [weak controller] in
            guard let controller else { return }
            onCancel(controller)
        }
        configureKeyViewLoop?(controller, panel)

        return presenter.present(
            window: panel,
            controller: controller,
            from: hostWindow,
            teardown: { [weak controller] in
                guard let controller else { return }
                teardown?(controller)
            },
            initialFocus: { [weak controller] in
                guard let controller else { return }
                initialFocus?(controller)
            }
        )
    }
}
