import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {
    // MARK: Tag suggestion

    /// Debounce before asking the model. Long enough that it does not fire mid-sentence;
    /// short enough to have an answer by the time the user reaches for Save.
    private static let tagSuggestionDebounce = Duration.milliseconds(900)

    /// Asks `SnippetTagSuggester` for tags once typing settles.
    ///
    /// New snippets only. Re-tagging an existing one would silently rewrite metadata the user
    /// may have curated by hand, and the sheet gives them no way to see that it happened.
    func scheduleTagSuggestion() {
        suggestionTask?.cancel()
        suggestionTask = nil
        guard existing == nil, SnippetTagSuggester.isActive else { return }
        let body = replacementView.string
        guard SnippetTagSuggester.shouldSuggest(body: body, isSecret: false) else {
            clearSuggestionChips()
            acceptance = nil
            return
        }
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return }
        let title = titleField.stringValue
        let names = groups.map(\.name)
        suggestionTask = Task { [weak self] in
            try? await Task.sleep(for: Self.tagSuggestionDebounce)
            guard !Task.isCancelled else { return }
            let suggestion = await SnippetTagSuggester.suggest(
                title: title,
                body: body,
                isSecret: false,
                groupNames: names
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.applyTagSuggestion(suggestion) }
        }
        #endif
    }

    /// Offers the suggestion. Applies none of it.
    ///
    /// Every chip starts off. A suggestion that the user never looks at therefore changes
    /// nothing about the snippet they save, which is the point: the model's read of a
    /// half-written body is a guess, and a guess should not be able to write to the library
    /// just because the user was typing quickly.
    func applyTagSuggestion(_ suggestion: SnippetTagSuggester.Suggestion) {
        clearSuggestionChips()
        let acceptance = TagSuggestionAcceptance(suggestion: suggestion)
        guard acceptance.hasAnythingToOffer else {
            self.acceptance = nil
            return
        }
        self.acceptance = acceptance

        guard let chipsRow else { return }
        for tag in suggestion.tags {
            let chip = ToggleChip(
                title: tag,
                symbol: "tag",
                isOn: false,
                help: loc.s("editor.tags.suggested.help"),
                target: self,
                action: #selector(suggestedTagChipTapped(_:))
            )
            suggestionChips.append(chip)
            insertChipBeforeTagField(chip, in: chipsRow)
        }
        if let name = suggestion.groupName {
            let chip = ToggleChip(
                title: name,
                symbol: "folder",
                isOn: false,
                help: loc.s("editor.group.suggested.help"),
                target: self,
                action: #selector(suggestedGroupChipTapped(_:))
            )
            groupSuggestionChip = chip
            suggestionChips.append(chip)
            insertChipBeforeTagField(chip, in: chipsRow)
        }
        rebuildKeyViewLoop()
    }

    private func insertChipBeforeTagField(_ chip: ToggleChip, in row: NSStackView) {
        if let index = row.arrangedSubviews.firstIndex(of: tagTokenField) {
            row.insertArrangedSubview(chip, at: index)
        } else {
            row.addArrangedSubview(chip)
        }
    }

    func clearSuggestionChips() {
        for chip in suggestionChips {
            chipsRow?.removeArrangedSubview(chip)
            chip.removeFromSuperview()
        }
        suggestionChips.removeAll()
        groupSuggestionChip = nil
        // A chip-driven group selection does not outlive the chip that caused it.
        if acceptance?.isGroupAccepted == true, let previous = groupSelectionBeforeSuggestion {
            selectGroup(id: previous)
        }
        groupSelectionBeforeSuggestion = nil
        rebuildKeyViewLoop()
    }

    /// Opens the scope editor. Unlike the other chips this one does not toggle: "all apps" is
    /// not the opposite of a specific list, and silently clearing one on a click would throw
    /// away exactly the thing the chip is advertising.
    @objc func appScopeChipTapped() {
        SnippetAppScopeSheet.present(
            from: view.window,
            scope: appScope,
            loc: loc
        ) { [weak self] result in
            guard let self, let result else { return }
            self.appScope = result
            self.appScopeChip?.update(
                title: SnippetAppScopeSummary.chipTitle(scope: result, loc: self.loc),
                isActive: result.isScoped
            )
        }
    }

    func configureTagTokenField() {
        tagTokenField.delegate = self
        tagTokenField.tokenizingCharacterSet = CharacterSet(charactersIn: ",\n\r")
        tagTokenField.placeholderString = loc.s("editor.tags.add.placeholder")
        tagTokenField.setThemedPlaceholder(loc.s("editor.tags.add.placeholder"))
        tagTokenField.target = self
        tagTokenField.action = #selector(tagTokensAction)
        tagTokenField.setAccessibilityLabel(loc.s("editor.tags.add.placeholder"))
        tagTokenField.setAccessibilityPlaceholderValue(loc.s("editor.tags.add.placeholder"))
        tagTokenField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tagTokenField.setContentCompressionResistancePriority(.required, for: .horizontal)
        tagTokenField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        tagTokenField.objectValue = seed?.tags ?? []
    }

    @objc func tagTokensAction() {
        // Tokenization and normalization are handled by `NSTokenFieldDelegate`.
    }

    /// Programmatically adds a single tag through the same `SnippetTagSuggester.normalizedTags`
    /// boundary used by `NSTokenFieldDelegate`.
    @discardableResult
    func addTag(_ raw: String) -> Bool {
        let accepted = SnippetTagSuggester.normalizedTags([raw], existing: keptExistingTags)
        guard let tag = accepted.first else {
            NSSound.beep()
            announcement(loc.s("ax.announce.editor.tagRejected"))
            return false
        }
        var tags = keptExistingTags
        tags.append(tag)
        tagTokenField.objectValue = tags
        return true
    }

    /// Validates uncommitted text in `tagTokenField` before ending field editing so invalid
    /// delimiter-bearing, overlong, or duplicate tags are rejected without silent data loss.
    /// The one rule for a typed tag token: accepted in normalized form, an exact duplicate of a
    /// tag already present (dropped silently, so it never blocks Save), or invalid.
    enum TagTokenDisposition: Equatable {
        case accept(String)
        case duplicate
        case invalid
    }

    static func tagTokenDisposition(_ raw: String, existing: [String]) -> TagTokenDisposition {
        if let tag = SnippetTagSuggester.normalizedTags([raw], existing: existing).first {
            return .accept(tag)
        }
        if !SnippetTagSuggester.normalizedTags([raw], existing: []).isEmpty {
            return .duplicate
        }
        return .invalid
    }

    /// Normalizes tokens committed by ending the edit (blur or Save), which AppKit adds without
    /// consulting `tokenField(_:shouldAdd:at:)`. Exact duplicates are dropped silently; invalid
    /// tokens are kept so Save rejects them with an announcement instead of losing them.
    func normalizeCommittedTagTokens() {
        let raw = tagTokenField.committedTokens
        var running: [String] = []
        var result: [String] = []
        for token in raw {
            switch Self.tagTokenDisposition(token, existing: running) {
            case .accept(let tag):
                running.append(tag)
                result.append(tag)
            case .duplicate:
                continue
            case .invalid:
                result.append(token)
            }
        }
        if result != raw {
            tagTokenField.objectValue = result
        }
    }

    func validateUncommittedTags(in editorString: String) -> Bool {
        let rawUncommitted = GlassTokenField.extractUncommittedText(from: editorString)
        guard !rawUncommitted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        let segments = rawUncommitted
            .components(separatedBy: tagTokenField.tokenizingCharacterSet)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else { return true }

        var runningExisting = tagTokenField.liveCommittedTokens
        for segment in segments {
            switch Self.tagTokenDisposition(segment, existing: runningExisting) {
            case .accept(let normalized):
                runningExisting.append(normalized)
            case .duplicate:
                continue
            case .invalid:
                NSSound.beep()
                announcement(loc.s("ax.announce.editor.tagRejected"))
                return false
            }
        }
        return true
    }

    /// Finalizes and validates custom tags before Save (covering both active field editors and
    /// headless programmatic edits). Returns `false` and preserves invalid text when rejected.
    func finalizeAndValidateTagsForSave() -> Bool {
        if let editor = tagTokenField.currentEditor() {
            guard validateUncommittedTags(in: editor.string) else {
                return false
            }
        }
        let rawTokens = tagTokenField.committedTokens
        guard !rawTokens.isEmpty else { return true }

        var runningExisting: [String] = []
        var normalized: [String] = []
        for raw in rawTokens {
            switch Self.tagTokenDisposition(raw, existing: runningExisting) {
            case .accept(let tag):
                runningExisting.append(tag)
                normalized.append(tag)
            case .duplicate:
                continue
            case .invalid:
                NSSound.beep()
                announcement(loc.s("ax.announce.editor.tagRejected"))
                return false
            }
        }
        if normalized != rawTokens {
            tagTokenField.objectValue = normalized
        }
        return true
    }

    /// Custom tags currently committed in `tagTokenField`, in their stored order.
    var keptExistingTags: [String] {
        tagTokenField.committedTokens
    }

    // MARK: - NSTokenFieldDelegate

    func tokenField(
        _ tokenField: NSTokenField,
        displayStringForRepresentedObject representedObject: Any
    ) -> String? {
        representedObject as? String
    }

    func tokenField(
        _ tokenField: NSTokenField,
        editingStringForRepresentedObject representedObject: Any
    ) -> String? {
        representedObject as? String
    }

    func tokenField(
        _ tokenField: NSTokenField,
        representedObjectForEditing editingString: String
    ) -> Any? {
        editingString
    }

    func tokenField(
        _ tokenField: NSTokenField,
        shouldAdd tokens: [Any],
        at index: Int
    ) -> [Any] {
        let rawStrings = tokens.compactMap { $0 as? String }
        if tokenField === aliasTokenField {
            let trimmed = rawStrings
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if trimmed.isEmpty {
                NSSound.beep()
                announcement(loc.s("ax.announce.editor.aliasRejected"))
                return []
            }
            DispatchQueue.main.async { [weak self] in
                self?.syncAliasTokensChange()
            }
            return trimmed
        }

        if tokenField === tagTokenField {
            var runningExisting = tagTokenField.liveCommittedTokens
            var accepted: [String] = []
            var rejectedNonEmpty: [String] = []
            for raw in rawStrings {
                let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !candidate.isEmpty else { continue }
                switch Self.tagTokenDisposition(candidate, existing: runningExisting) {
                case .accept(let normalized):
                    runningExisting.append(normalized)
                    accepted.append(normalized)
                case .duplicate:
                    continue
                case .invalid:
                    rejectedNonEmpty.append(candidate)
                }
            }
            // Whitespace-only input and exact duplicates are silent no-ops.
            if !rejectedNonEmpty.isEmpty {
                NSSound.beep()
                announcement(loc.s("ax.announce.editor.tagRejected"))
                if !rejectedNonEmpty.isEmpty {
                    let preserved = rejectedNonEmpty.joined(separator: ", ")
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let editor = self.tagTokenField.currentEditor() else { return }
                        let existingText = editor.string
                        let range = NSRange(location: (existingText as NSString).length, length: 0)
                        editor.replaceCharacters(in: range, with: preserved)
                        editor.selectedRange = NSRange(
                            location: range.location,
                            length: (preserved as NSString).length
                        )
                    }
                }
            }
            return accepted
        }

        return tokens
    }

    @objc private func suggestedTagChipTapped(_ sender: ToggleChip) {
        sender.isOn.toggle()
        acceptance?.setTag(sender.title, accepted: sender.isOn)
    }

    /// The one suggestion chip with an immediate effect — the group popup has to show the
    /// change for the user to judge it. Switching it back off restores what was selected before.
    @objc private func suggestedGroupChipTapped(_ sender: ToggleChip) {
        sender.isOn.toggle()
        acceptance?.setGroupAccepted(sender.isOn)
        if sender.isOn {
            groupSelectionBeforeSuggestion = selectedGroupID
            if let name = acceptance?.suggestion.groupName,
               let group = groups.first(where: { $0.name == name }) {
                selectGroup(id: group.id)
            }
        } else if let previous = groupSelectionBeforeSuggestion {
            selectGroup(id: previous)
            groupSelectionBeforeSuggestion = nil
        }
    }

    private func selectGroup(id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groupPopup.selectItem(at: index)
    }
}
