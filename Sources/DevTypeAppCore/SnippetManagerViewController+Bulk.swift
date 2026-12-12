import AppKit
import Carbon.HIToolbox
import ExpanderEngine

extension SnippetManagerViewController {
    // MARK: - Bulk Operations

    @objc func selectAllSnippets() {
        flushPendingFilter()
        tableView.selectAll(nil)
    }

    @objc func bulkEnableSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        mutate(loc.s("manager.bulk.enable")) { groups in
            for gi in groups.indices {
                for si in groups[gi].snippets.indices {
                    if selectedIDs.contains(groups[gi].snippets[si].id) {
                        groups[gi].snippets[si].enabled = true
                    }
                }
            }
        }
    }

    @objc func bulkDisableSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        mutate(loc.s("manager.bulk.disable")) { groups in
            for gi in groups.indices {
                for si in groups[gi].snippets.indices {
                    if selectedIDs.contains(groups[gi].snippets[si].id) {
                        groups[gi].snippets[si].enabled = false
                    }
                }
            }
        }
    }

    @objc private func bulkMoveSelected(_ sender: NSButton) {
        guard !tableView.selectedRowIndexes.isEmpty else { return }
        // The selection is deliberately not captured here: `confirmBulkMove` reads it again
        // when a destination is chosen, and that later read is the one that must win.

        let menu = NSMenu()
        for group in groups {
            let item = NSMenuItem(title: group.name, action: #selector(confirmBulkMove(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = group.id
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    /// Menu items are not views, so anchor the destination chooser to the overflow
    /// control that opened them instead of force-casting the item to `NSButton`.
    @objc func bulkMoveFromOverflow(_ sender: NSMenuItem) {
        guard let bulkOverflowButton else { return }
        bulkMoveSelected(bulkOverflowButton)
    }

    @objc private func confirmBulkMove(_ sender: NSMenuItem) {
        guard let destID = sender.representedObject as? UUID else { return }
        let selectedRows = tableView.selectedRowIndexes
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })

        mutate(loc.s("manager.bulk.moveToGroup")) { groups in
            guard let destGI = groups.firstIndex(where: { $0.id == destID }) else { return }
            var movedSnippets: [SnippetModel] = []
            for gi in groups.indices {
                if groups[gi].id == destID { continue }
                movedSnippets.append(contentsOf: groups[gi].snippets.filter { selectedIDs.contains($0.id) })
                groups[gi].snippets.removeAll(where: { selectedIDs.contains($0.id) })
            }
            groups[destGI].snippets.append(contentsOf: movedSnippets)
        }
    }

    @objc func bulkDuplicateSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        guard selectedSnippets.count == selectedRows.count else { return }

        duplicateSnippets(selectedSnippets, actionName: loc.s("manager.bulk.duplicate"))
    }

    @objc func bulkDeleteSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        let selectedIDs = Set(selectedSnippets.map(\.id))
        guard selectedIDs.count == selectedSnippets.count else {
            DevTypeAlert.warn(
                title: loc.s("library.save.title"),
                message: loc.s("manager.action.stale.message"),
                window: view.window
            )
            return
        }

        DevTypeAlert.confirm(
            title: loc.s("manager.bulk.delete.confirm.title", selectedIDs.count),
            message: loc.s("manager.bulk.delete.confirm.message", selectedIDs.count),
            confirmTitle: loc.s("common.delete"),
            destructive: true,
            style: .critical,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            self.mutateValidated(self.loc.s("manager.bulk.delete")) { groups in
                let liveByID = Dictionary(grouping: groups.flatMap(\.snippets), by: \.id)
                guard selectedSnippets.allSatisfy({ expected in
                    liveByID[expected.id] == [expected]
                }) else { return false }
                for gi in groups.indices {
                    groups[gi].snippets.removeAll(where: { selectedIDs.contains($0.id) })
                }
                return true
            }
        }
    }

    @objc func bulkExportSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedIDs = Set(selectedRows.compactMap { $0 < snippets.count ? snippets[$0].id : nil })
        guard !selectedIDs.isEmpty else { return }

        LibraryExporter.present(from: view.window, restrictedTo: selectedIDs)
    }

    @objc func bulkPrefixSuffixSelected() {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard !selectedRows.isEmpty else { return }
        let selectedSnippets = selectedRows.compactMap { $0 < snippets.count ? snippets[$0] : nil }
        let selectedIDs = Set(selectedSnippets.map(\.id))
        guard selectedIDs.count == selectedSnippets.count else {
            DevTypeAlert.warn(
                title: loc.s("library.save.title"),
                message: loc.s("manager.action.stale.message"),
                window: view.window
            )
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = loc.s("manager.bulk.prefixSuffix.title")
        alert.informativeText = loc.s("manager.bulk.prefixSuffix.informative")
        let applyButton = alert.addButton(
            withTitle: loc.s("manager.bulk.prefixSuffix.apply", selectedSnippets.count)
        )
        alert.addButton(withTitle: loc.s("common.cancel"))

        let accessory = BulkPrefixSuffixAccessoryController(
            selectedSnippets: selectedSnippets,
            applyButton: applyButton,
            localization: loc
        )
        alert.accessoryView = accessory.view
        alert.layout()
        alert.window.initialFirstResponder = accessory.prefixField

        if let window = view.window {
            alert.beginSheetModal(for: window) { [weak self] response in
                let prefix = accessory.prefix
                let suffix = accessory.suffix
                let skipEmptyTriggers = accessory.skipEmptyTriggers
                guard let self, response == .alertFirstButtonReturn else { return }
                self.applyBulkPrefixSuffix(
                    to: selectedSnippets,
                    prefix: prefix,
                    suffix: suffix,
                    skipEmptyTriggers: skipEmptyTriggers
                )
            }
        }
    }

    func applyBulkPrefixSuffix(
        to selectedSnippets: [SnippetModel],
        prefix: String,
        suffix: String,
        skipEmptyTriggers: Bool,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) {
        guard !prefix.isEmpty || !suffix.isEmpty else { return }
        guard selectedSnippets.contains(where: { !skipEmptyTriggers || !$0.triggerKeyword.isEmpty }) else {
            return
        }
        let selectedIDs = Set(selectedSnippets.map(\.id))
        mutateValidated(loc.s("manager.bulk.prefixSuffix"), completion: completion) { groups in
            let liveByID = Dictionary(grouping: groups.flatMap(\.snippets), by: \.id)
            guard selectedSnippets.allSatisfy({ expected in
                liveByID[expected.id] == [expected]
            }) else { return false }

            for gi in groups.indices {
                for si in groups[gi].snippets.indices {
                    guard selectedIDs.contains(groups[gi].snippets[si].id) else { continue }
                    if skipEmptyTriggers && groups[gi].snippets[si].triggerKeyword.isEmpty {
                        continue
                    }
                    groups[gi].snippets[si].triggerKeyword =
                        prefix + groups[gi].snippets[si].triggerKeyword + suffix
                }
            }
            return true
        }
    }
}

struct BulkPrefixSuffixPreviewState: Equatable {
    let eligibleCount: Int
    let skippedCount: Int
    let canApply: Bool
    let applyButtonTitle: String
    let previewText: String

    static func evaluate(
        snippets: [SnippetModel],
        prefix: String,
        suffix: String,
        skipEmptyTriggers: Bool,
        localization loc: LocalizationManager = .shared
    ) -> BulkPrefixSuffixPreviewState {
        let eligible = skipEmptyTriggers
            ? snippets.filter { !$0.triggerKeyword.isEmpty }
            : snippets
        let skippedCount = snippets.count - eligible.count
        let hasInput = !prefix.isEmpty || !suffix.isEmpty
        let canApply = hasInput && !eligible.isEmpty
        let applyTitle = loc.s("manager.bulk.prefixSuffix.apply", eligible.count)

        let skippedSuffix = skippedCount > 0
            ? " · " + loc.s("manager.bulk.prefixSuffix.preview.skipped", skippedCount)
            : ""

        let previewText: String
        if eligible.isEmpty {
            previewText = loc.s("manager.bulk.prefixSuffix.preview.noChanges") + skippedSuffix
        } else if !hasInput {
            previewText = loc.s("manager.bulk.prefixSuffix.preview.empty") + skippedSuffix
        } else {
            let noneLabel = loc.s("manager.bulk.prefixSuffix.preview.none")
            let samples = eligible.prefix(2).map { snippet -> String in
                let before = snippet.triggerKeyword.isEmpty ? noneLabel : snippet.triggerKeyword
                let after = prefix + snippet.triggerKeyword + suffix
                return "\(before) -> \(after)"
            }
            var summary = samples.joined(separator: ", ")
            if eligible.count > 2 {
                summary += " " + loc.s("manager.bulk.prefixSuffix.preview.more", eligible.count - 2)
            }
            previewText = loc.s("manager.bulk.prefixSuffix.preview.format", summary) + skippedSuffix
        }

        return BulkPrefixSuffixPreviewState(
            eligibleCount: eligible.count,
            skippedCount: skippedCount,
            canApply: canApply,
            applyButtonTitle: applyTitle,
            previewText: previewText
        )
    }
}

@MainActor
final class BulkPrefixSuffixAccessoryController: NSObject, NSTextFieldDelegate {
    static let accessorySize = NSSize(width: 300, height: 172)

    let view: NSView
    let prefixField: NSTextField
    let suffixField: NSTextField
    let skipEmptyCheckbox: NSButton
    let previewLabel: NSTextField

    private let selectedSnippets: [SnippetModel]
    private let localization: LocalizationManager
    private weak var applyButton: NSButton?

    var prefix: String { prefixField.stringValue }
    var suffix: String { suffixField.stringValue }
    var skipEmptyTriggers: Bool { skipEmptyCheckbox.state == .on }

    init(
        selectedSnippets: [SnippetModel],
        applyButton: NSButton?,
        localization: LocalizationManager = .shared
    ) {
        self.selectedSnippets = selectedSnippets
        self.applyButton = applyButton
        self.localization = localization

        let container = NSView(frame: NSRect(origin: .zero, size: Self.accessorySize))

        let prefixLabel = DevTypeTheme.makeFieldCaption(
            localization.s("manager.bulk.prefixSuffix.prefix")
        )
        let prefixField = NSTextField()
        prefixField.translatesAutoresizingMaskIntoConstraints = false
        prefixField.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        prefixField.setAccessibilityLabel(localization.s("manager.bulk.prefixSuffix.prefix"))

        let suffixLabel = DevTypeTheme.makeFieldCaption(
            localization.s("manager.bulk.prefixSuffix.suffix")
        )
        let suffixField = NSTextField()
        suffixField.translatesAutoresizingMaskIntoConstraints = false
        suffixField.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        suffixField.setAccessibilityLabel(localization.s("manager.bulk.prefixSuffix.suffix"))

        let skipCheckbox = NSButton(
            checkboxWithTitle: localization.s("manager.bulk.prefixSuffix.skipEmpty"),
            target: nil,
            action: nil
        )
        skipCheckbox.translatesAutoresizingMaskIntoConstraints = false
        skipCheckbox.state = .on

        let previewBox = NSBox()
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.boxType = .custom
        previewBox.titlePosition = .noTitle
        previewBox.cornerRadius = 6
        previewBox.borderWidth = 1
        previewBox.borderColor = NSColor.separatorColor
        previewBox.fillColor = NSColor.controlBackgroundColor
        previewBox.contentViewMargins = NSSize(width: 8, height: 6)

        let previewLabel = DevTypeTheme.makeLabel(
            "",
            style: .caption,
            family: .monospaced,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.maximumNumberOfLines = 2
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewBox.contentView?.addSubview(previewLabel)

        self.view = container
        self.prefixField = prefixField
        self.suffixField = suffixField
        self.skipEmptyCheckbox = skipCheckbox
        self.previewLabel = previewLabel

        super.init()

        prefixField.delegate = self
        suffixField.delegate = self
        skipCheckbox.target = self
        skipCheckbox.action = #selector(skipEmptyToggled)

        container.addSubview(prefixLabel)
        container.addSubview(prefixField)
        container.addSubview(suffixLabel)
        container.addSubview(suffixField)
        container.addSubview(skipCheckbox)
        container.addSubview(previewBox)

        var constraints: [NSLayoutConstraint] = [
            prefixLabel.topAnchor.constraint(equalTo: container.topAnchor),
            prefixLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            prefixLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            prefixField.topAnchor.constraint(equalTo: prefixLabel.bottomAnchor, constant: 4),
            prefixField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            prefixField.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            suffixLabel.topAnchor.constraint(equalTo: prefixField.bottomAnchor, constant: 8),
            suffixLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            suffixLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            suffixField.topAnchor.constraint(equalTo: suffixLabel.bottomAnchor, constant: 4),
            suffixField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            suffixField.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            skipCheckbox.topAnchor.constraint(equalTo: suffixField.bottomAnchor, constant: 10),
            skipCheckbox.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            skipCheckbox.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),

            previewBox.topAnchor.constraint(equalTo: skipCheckbox.bottomAnchor, constant: 8),
            previewBox.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            previewBox.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            previewBox.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ]

        if let boxContent = previewBox.contentView {
            constraints.append(contentsOf: [
                previewLabel.topAnchor.constraint(equalTo: boxContent.topAnchor),
                previewLabel.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor),
                previewLabel.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor),
                previewLabel.bottomAnchor.constraint(lessThanOrEqualTo: boxContent.bottomAnchor)
            ])
        }

        NSLayoutConstraint.activate(constraints)
        container.layoutSubtreeIfNeeded()
        refresh()
    }

    func controlTextDidChange(_ obj: Notification) {
        refresh()
    }

    @objc private func skipEmptyToggled() {
        refresh()
    }

    func refresh() {
        let state = BulkPrefixSuffixPreviewState.evaluate(
            snippets: selectedSnippets,
            prefix: prefixField.stringValue,
            suffix: suffixField.stringValue,
            skipEmptyTriggers: skipEmptyCheckbox.state == .on,
            localization: localization
        )
        previewLabel.stringValue = state.previewText
        applyButton?.title = state.applyButtonTitle
        applyButton?.isEnabled = state.canApply
    }
}
