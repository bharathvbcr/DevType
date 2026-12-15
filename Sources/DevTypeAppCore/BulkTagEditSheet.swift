import AppKit
import ExpanderEngine

final class BulkTagEditKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Confirmed options returned by `BulkTagEditSheet`.
struct BulkTagEditOptions: Equatable {
    var tagsToAdd: [String]
    var tagsToRemove: [String]
}

/// Pure planning model for bulk adding/removing tags across selected snippets.
struct BulkTagEditPlan: Equatable {
    let tagsToAdd: [String]
    let tagsToRemove: [String]
    let existingTags: [String]
    let changedCount: Int
    let canApply: Bool

    /// Parses comma-separated tag input into trimmed, case-insensitively deduplicated tags.
    static func parseTags(_ raw: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for component in raw.split(separator: ",") {
            let trimmed = component.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if seen.insert(lower).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// Unique tags currently present across `snippets`, sorted alphabetically.
    static func existingTags(in snippets: [SnippetModel]) -> [String] {
        var displayByLower: [String: String] = [:]
        for snippet in snippets {
            for tag in snippet.tags {
                let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let lower = trimmed.lowercased()
                if displayByLower[lower] == nil {
                    displayByLower[lower] = trimmed
                }
            }
        }
        return displayByLower.values.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    /// Computes the resulting tag array for a single snippet after removing `remove` and adding `add`.
    static func apply(to currentTags: [String], add: [String], remove: [String]) -> [String] {
        let removeLower = Set(remove.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var kept: [String] = []
        var seenLower: Set<String> = []
        for tag in currentTags {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if removeLower.contains(lower) { continue }
            if seenLower.insert(lower).inserted {
                kept.append(trimmed)
            }
        }
        for tag in add {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if seenLower.insert(lower).inserted {
                kept.append(trimmed)
            }
        }
        return kept
    }

    static func make(
        snippets: [SnippetModel],
        addInput: String,
        removeInput: String
    ) -> BulkTagEditPlan {
        let add = parseTags(addInput)
        let remove = parseTags(removeInput)
        let existing = existingTags(in: snippets)
        var changedCount = 0
        for snippet in snippets {
            let updated = apply(to: snippet.tags, add: add, remove: remove)
            if updated != snippet.tags {
                changedCount += 1
            }
        }
        return BulkTagEditPlan(
            tagsToAdd: add,
            tagsToRemove: remove,
            existingTags: existing,
            changedCount: changedCount,
            canApply: (!add.isEmpty || !remove.isEmpty) && changedCount > 0
        )
    }
}

/// Crimson Glass modal sheet for bulk adding and removing tags across selected snippets.
enum BulkTagEditSheet {
    static let panelSize = NSSize(width: 440, height: 340)

    private static let presenter = ModalSheetPresenter(context: "BulkTagEdit")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        snippets: [SnippetModel],
        loc: LocalizationManager = .shared,
        completion: @escaping (BulkTagEditOptions?) -> Void
    ) {
        if presenter.isOpen { return }
        let panel = BulkTagEditKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        let panelTitle = loc.s("manager.bulk.tags.title")
        panel.title = panelTitle
        panel.setAccessibilityTitle(panelTitle)
        panel.setAccessibilityLabel(panelTitle)

        let controller = BulkTagEditController(
            snippets: snippets,
            loc: loc,
            onFinish: { result in
                presenter.dismiss {
                    completion(result)
                }
            }
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(panelSize)
        panel.submitHandler = { [weak controller] in
            controller?.submitFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }

        presenter.present(
            window: panel,
            controller: controller,
            from: hostWindow,
            teardown: { [weak controller] in
                controller?.announcementCoordinator.reset()
            },
            initialFocus: {
                controller.focusAddField()
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Controller

final class BulkTagEditController: NSViewController, NSTextFieldDelegate {
    private let snippets: [SnippetModel]
    private let loc: LocalizationManager
    private let onFinish: (BulkTagEditOptions?) -> Void

    let addTagsField = GlassTextField()
    let removeTagsField = GlassTextField()
    let existingTagsLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    let summaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        color: DevTypeTheme.textSecondary
    )
    let cancelButton: CapsuleButton
    let applyButton: CapsuleButton
    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private(set) var currentPlan: BulkTagEditPlan

    init(
        snippets: [SnippetModel],
        loc: LocalizationManager,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onFinish: @escaping (BulkTagEditOptions?) -> Void
    ) {
        self.snippets = snippets
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
        self.onFinish = onFinish
        self.cancelButton = CapsuleButton(title: loc.s("common.cancel"), style: .secondary)
        self.applyButton = CapsuleButton(title: loc.s("manager.bulk.tags.applyDisabled"), style: .primary)
        self.currentPlan = BulkTagEditPlan.make(snippets: snippets, addInput: "", removeInput: "")
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: BulkTagEditSheet.panelSize)
        let root = glass.contentView

        let headerLabel = DevTypeTheme.makeLabel(
            loc.s("manager.bulk.tags.title"),
            style: .headline,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("manager.bulk.tags.subtitle"),
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.preferredMaxLayoutWidth = BulkTagEditSheet.panelSize.width - 40

        let addCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.tags.addLabel"))
        addTagsField.placeholderString = loc.s("manager.bulk.tags.addPlaceholder")
        addTagsField.dtBindFont(style: .body, weight: .regular)
        addTagsField.delegate = self
        addTagsField.setAccessibilityLabel(loc.s("manager.bulk.tags.ax.add"))

        let removeCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.tags.removeLabel"))
        removeTagsField.placeholderString = loc.s("manager.bulk.tags.removePlaceholder")
        removeTagsField.dtBindFont(style: .body, weight: .regular)
        removeTagsField.delegate = self
        removeTagsField.setAccessibilityLabel(loc.s("manager.bulk.tags.ax.remove"))

        existingTagsLabel.translatesAutoresizingMaskIntoConstraints = false
        existingTagsLabel.maximumNumberOfLines = 2
        existingTagsLabel.preferredMaxLayoutWidth = BulkTagEditSheet.panelSize.width - 40
        if currentPlan.existingTags.isEmpty {
            existingTagsLabel.isHidden = true
        } else {
            existingTagsLabel.stringValue = loc.s(
                "manager.bulk.tags.existing",
                currentPlan.existingTags.joined(separator: ", ")
            )
        }

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        applyButton.target = self
        applyButton.action = #selector(applyTapped)

        let buttonStack = NSStackView(views: [cancelButton, applyButton])
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 10
        buttonStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerLabel)
        root.addSubview(subtitleLabel)
        root.addSubview(addCaption)
        root.addSubview(addTagsField)
        root.addSubview(removeCaption)
        root.addSubview(removeTagsField)
        root.addSubview(existingTagsLabel)
        root.addSubview(summaryLabel)
        root.addSubview(buttonStack)

        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            headerLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            headerLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            subtitleLabel.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            subtitleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            addCaption.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 16),
            addCaption.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            addCaption.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            addTagsField.topAnchor.constraint(equalTo: addCaption.bottomAnchor, constant: 4),
            addTagsField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            addTagsField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            removeCaption.topAnchor.constraint(equalTo: addTagsField.bottomAnchor, constant: 12),
            removeCaption.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            removeCaption.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            removeTagsField.topAnchor.constraint(equalTo: removeCaption.bottomAnchor, constant: 4),
            removeTagsField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            removeTagsField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            existingTagsLabel.topAnchor.constraint(equalTo: removeTagsField.bottomAnchor, constant: 8),
            existingTagsLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            existingTagsLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            summaryLabel.bottomAnchor.constraint(equalTo: buttonStack.topAnchor, constant: -14),
            summaryLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            summaryLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            buttonStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttonStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18)
        ])

        refreshPlan(announce: false)
        self.view = glass
    }

    func focusAddField() {
        view.window?.makeFirstResponder(addTagsField)
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshPlan()
    }

    func submitFromKeyboard() {
        guard currentPlan.canApply else { return }
        applyTapped()
    }

    func cancelFromKeyboard() {
        cancelTapped()
    }

    private func refreshPlan(announce: Bool = true) {
        currentPlan = BulkTagEditPlan.make(
            snippets: snippets,
            addInput: addTagsField.stringValue,
            removeInput: removeTagsField.stringValue
        )
        applyButton.isEnabled = currentPlan.canApply
        if currentPlan.canApply {
            applyButton.title = loc.p("manager.bulk.tags.apply", count: currentPlan.changedCount, currentPlan.changedCount)
            summaryLabel.stringValue = loc.p("manager.bulk.tags.summary", count: currentPlan.changedCount, currentPlan.changedCount)
        } else {
            applyButton.title = loc.s("manager.bulk.tags.applyDisabled")
            summaryLabel.stringValue = loc.s("manager.bulk.tags.noChanges")
        }
        if announce {
            announcementCoordinator.announceCoalesced(summaryLabel.stringValue)
        }
    }

    @objc private func cancelTapped() {
        onFinish(nil)
    }

    @objc private func applyTapped() {
        guard currentPlan.canApply else { return }
        onFinish(BulkTagEditOptions(
            tagsToAdd: currentPlan.tagsToAdd,
            tagsToRemove: currentPlan.tagsToRemove
        ))
    }
}
