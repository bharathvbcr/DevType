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
        FormModalSheetScaffold.present(
            presenter: presenter,
            panelSize: panelSize,
            from: hostWindow,
            loc: loc,
            makePanel: { rect in
                BulkTagEditKeyablePanel(
                    contentRect: rect,
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
            },
            makeController: { onFinish in
                BulkTagEditController(
                    snippets: snippets,
                    loc: loc,
                    onFinish: onFinish
                )
            },
            onSubmit: { $0.submitFromKeyboard() },
            onCancel: { $0.cancelFromKeyboard() },
            configureKeyViewLoop: { controller, panel in
                controller.rebuildKeyViewLoop(in: panel)
            },
            initialFocus: { $0.focusAddField() },
            completion: completion
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Controller

final class BulkTagEditController: NSViewController, NSTextFieldDelegate, ModalSheetDirtyStateChecking {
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
    private(set) var scaffold: FormModalSheetScaffold?
    private(set) var currentPlan: BulkTagEditPlan

    var hasUnsavedChanges: Bool {
        !addTagsField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !removeTagsField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(
        snippets: [SnippetModel],
        loc: LocalizationManager,
        onFinish: @escaping (BulkTagEditOptions?) -> Void
    ) {
        self.snippets = snippets
        self.loc = loc
        self.onFinish = onFinish
        self.cancelButton = CapsuleButton(title: loc.s("common.cancel"), style: .secondary)
        self.applyButton = CapsuleButton(title: loc.s("manager.bulk.tags.applyDisabled"), style: .primary)
        self.currentPlan = BulkTagEditPlan.make(snippets: snippets, addInput: "", removeInput: "")
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        applyButton.target = self
        applyButton.action = #selector(applyTapped)

        let scaffold = FormModalSheetScaffold(
            panelSize: BulkTagEditSheet.panelSize,
            title: loc.s("manager.bulk.tags.title"),
            subtitle: loc.s("manager.bulk.tags.subtitle"),
            footerAccessoryView: summaryLabel,
            cancelButton: cancelButton,
            primaryButton: applyButton
        )
        self.scaffold = scaffold

        let form = scaffold.formContentView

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

        form.addSubview(addCaption)
        form.addSubview(addTagsField)
        form.addSubview(removeCaption)
        form.addSubview(removeTagsField)
        form.addSubview(existingTagsLabel)

        var constraints: [NSLayoutConstraint] = [
            addCaption.topAnchor.constraint(equalTo: form.topAnchor),
            addCaption.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            addCaption.trailingAnchor.constraint(equalTo: form.trailingAnchor),

            addTagsField.topAnchor.constraint(equalTo: addCaption.bottomAnchor, constant: 4),
            addTagsField.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            addTagsField.trailingAnchor.constraint(equalTo: form.trailingAnchor),

            removeCaption.topAnchor.constraint(equalTo: addTagsField.bottomAnchor, constant: 12),
            removeCaption.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            removeCaption.trailingAnchor.constraint(equalTo: form.trailingAnchor),

            removeTagsField.topAnchor.constraint(equalTo: removeCaption.bottomAnchor, constant: 4),
            removeTagsField.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            removeTagsField.trailingAnchor.constraint(equalTo: form.trailingAnchor)
        ]

        if currentPlan.existingTags.isEmpty {
            constraints.append(
                removeTagsField.bottomAnchor.constraint(equalTo: form.bottomAnchor)
            )
        } else {
            constraints.append(contentsOf: [
                existingTagsLabel.topAnchor.constraint(equalTo: removeTagsField.bottomAnchor, constant: 8),
                existingTagsLabel.leadingAnchor.constraint(equalTo: form.leadingAnchor),
                existingTagsLabel.trailingAnchor.constraint(equalTo: form.trailingAnchor),
                existingTagsLabel.bottomAnchor.constraint(equalTo: form.bottomAnchor)
            ])
        }

        NSLayoutConstraint.activate(constraints)

        self.view = scaffold.glassView
        refreshPlan()
    }

    func focusAddField() {
        if let window = view.window {
            window.makeFirstResponder(addTagsField)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.view.window?.makeFirstResponder(self.addTagsField)
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        scaffold?.updateKeyViewLoop(
            bodySections: [
                [addTagsField, removeTagsField]
            ],
            in: window ?? (isViewLoaded ? view.window : nil),
            preferredInitialFirstResponder: addTagsField
        ) ?? []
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

    private func refreshPlan() {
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
        rebuildKeyViewLoop()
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
