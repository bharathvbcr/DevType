import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {
    // MARK: Building blocks

    func caption(_ text: String) -> NSTextField { DevTypeTheme.makeFieldCaption(text) }

    func placeholder(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .foregroundColor: DevTypeTheme.textTertiary,
            .font: DevTypeTheme.font(.body)
        ])
    }

    func configureGroupPopup() {
        groupPopup.translatesAutoresizingMaskIntoConstraints = false
        groupPopup.pullsDown = false
        groupPopup.dtBindFont(style: .footnote, weight: .medium)
        // A popup's intrinsic width is its *widest* item, and group names are user-typed: one
        // long name widened the whole panel before anything was typed into it. It is pinned to
        // its column by constraints; let it truncate there.
        groupPopup.lineBreakMode = .byTruncatingTail
        groupPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // §4: the caption above it is a separate view.
        groupPopup.setAccessibilityLabel(loc.s("editor.group"))
        let menu = NSMenu()
        for group in groups {
            let item = NSMenuItem(title: group.name, action: nil, keyEquivalent: "")
            item.representedObject = group.id.uuidString
            item.image = DevTypeTheme.tintedSymbol(
                group.symbol,
                size: 12,
                weight: .medium,
                color: group.enabled ? DevTypeTheme.tint(forGroupColorHex: group.colorHex) : DevTypeTheme.textTertiary
            )
            menu.addItem(item)
        }
        groupPopup.menu = menu
        if let id = initialGroupID,
           let index = groups.firstIndex(where: { $0.id == id }) {
            groupPopup.selectItem(at: index)
        }
        // Records the user's intent, nothing else — see `groupSelectionChangedManually`.
        groupPopup.target = self
        groupPopup.action = #selector(groupPopupChanged)
    }

    @objc private func groupPopupChanged() {
        // A choice made in the popup itself supersedes the suggested one — the chip must stop
        // presenting itself as the reason for the current selection.
        acceptance?.groupSelectionChangedManually()
        groupSuggestionChip?.isOn = false
        groupSelectionBeforeSuggestion = nil
        refreshDelimiterModePopup()
        refreshCaseModePopup()
        triggerDidChange()
    }

    func configureDelimiterModePopup(selectedOverride: ExpansionDelimiterMode?) {
        delimiterModePopup.translatesAutoresizingMaskIntoConstraints = false
        delimiterModePopup.pullsDown = false
        delimiterModePopup.controlSize = .small
        delimiterModePopup.dtBindFont(style: .footnote, weight: .medium)
        delimiterModePopup.lineBreakMode = .byTruncatingTail
        delimiterModePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        delimiterModePopup.setAccessibilityLabel(loc.s("ax.editor.delimiterMode"))
        delimiterModePopup.target = self
        delimiterModePopup.action = #selector(delimiterModePopupChanged)

        rebuildDelimiterModeMenu(selecting: selectedOverride)
        refreshDelimiterInheritedBadge()
    }

    func refreshDelimiterModePopup() {
        rebuildDelimiterModeMenu(selecting: selectedDelimiterModeOverride)
        refreshDelimiterInheritedBadge()
    }

    private func rebuildDelimiterModeMenu(selecting override: ExpansionDelimiterMode?) {
        let inheritedLabel = localizedDelimiterModeName(inheritedGroupDelimiterMode())
        let menu = NSMenu()

        let inheritItem = NSMenuItem(
            title: loc.s("editor.delimiterMode.inherit", inheritedLabel),
            action: nil,
            keyEquivalent: ""
        )
        inheritItem.representedObject = ""
        menu.addItem(inheritItem)

        for mode in [ExpansionDelimiterMode.immediate, .keepDelimiter, .abandonDelimiter] {
            let item = NSMenuItem(
                title: localizedDelimiterModeName(mode),
                action: nil,
                keyEquivalent: ""
            )
            item.representedObject = mode.rawValue
            menu.addItem(item)
        }
        delimiterModePopup.menu = menu

        if let override,
           let index = [ExpansionDelimiterMode.immediate, .keepDelimiter, .abandonDelimiter].firstIndex(of: override) {
            delimiterModePopup.selectItem(at: index + 1)
        } else {
            delimiterModePopup.selectItem(at: 0)
        }
    }

    @objc private func delimiterModePopupChanged() {
        refreshDelimiterInheritedBadge()
        triggerDidChange()
    }

    func refreshDelimiterInheritedBadge() {
        delimiterInheritedBadge.isHidden = selectedDelimiterModeOverride != nil
    }

    var selectedDelimiterModeOverride: ExpansionDelimiterMode? {
        guard let raw = delimiterModePopup.selectedItem?.representedObject as? String,
              !raw.isEmpty else {
            return nil
        }
        return ExpansionDelimiterMode(rawValue: raw)
    }

    var selectedGroup: SnippetGroup? {
        guard let id = selectedGroupID else { return groups.first }
        return groups.first { $0.id == id } ?? groups.first
    }

    func effectiveTriggerForDraft(rawTrigger: String) -> String {
        SnippetTriggerAuthoringEvaluator.effectiveTrigger(
            rawTrigger: rawTrigger,
            isRegexTrigger: regexChip?.isOn ?? false,
            ignoreGroupAffixes: ignoreGroupAffixesChip?.isOn ?? false,
            groupID: selectedGroup?.id,
            groups: groups
        )
    }

    func inheritedGroupDelimiterMode() -> ExpansionDelimiterMode {
        if let group = selectedGroup, let policy = group.expansionPolicy {
            return policy.delimiterMode
        }
        let trigger = effectiveTriggerForDraft(rawTrigger: triggerField.stringValue)
        if ParameterizedTriggerParser.containsPlaceholderSyntax(trigger) {
            return .keepDelimiter
        }
        if let first = trigger.first, !AbbreviationMatcher.isWordCharacter(first) {
            return .immediate
        }
        let legacyBoundary = seed?.requireWordBoundary ?? true
        return legacyBoundary ? .keepDelimiter : .immediate
    }

    func effectiveDelimiterModeForDraft() -> ExpansionDelimiterMode {
        selectedDelimiterModeOverride ?? inheritedGroupDelimiterMode()
    }

    func effectiveDelimiterSetForDraft() -> DelimiterSet {
        selectedGroup?.effectiveExpansionPolicy.delimiterSet ?? .allNonWord
    }

    func localizedDelimiterModeName(_ mode: ExpansionDelimiterMode) -> String {
        switch mode {
        case .immediate:
            return loc.s("groupeditor.expansionMode.immediate")
        case .keepDelimiter:
            return loc.s("groupeditor.expansionMode.keepDelimiter")
        case .abandonDelimiter:
            return loc.s("groupeditor.expansionMode.abandonDelimiter")
        }
    }

    func localizedDelimiterSetName(_ set: DelimiterSet) -> String {
        switch set {
        case .allNonWord:
            return loc.s("groupeditor.delimiterSet.allNonWord")
        case .whitespaceOnly:
            return loc.s("groupeditor.delimiterSet.whitespaceOnly")
        case .custom:
            return loc.s("groupeditor.delimiterSet.custom")
        }
    }

    func configureCaseModePopup(selectedOverride: CaseMatchingMode?) {
        caseModePopup.translatesAutoresizingMaskIntoConstraints = false
        caseModePopup.pullsDown = false
        caseModePopup.controlSize = .small
        caseModePopup.dtBindFont(style: .footnote, weight: .medium)
        caseModePopup.lineBreakMode = .byTruncatingTail
        caseModePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        caseModePopup.setAccessibilityLabel(loc.s("ax.editor.caseMode"))
        caseModePopup.target = self
        caseModePopup.action = #selector(caseModePopupChanged)

        rebuildCaseModeMenu(selecting: selectedOverride)
        refreshCaseModeInheritedBadge()
    }

    func refreshCaseModePopup() {
        rebuildCaseModeMenu(selecting: selectedCaseModeOverride)
        refreshCaseModeInheritedBadge()
    }

    private func rebuildCaseModeMenu(selecting override: CaseMatchingMode?) {
        let inheritedLabel = localizedCaseModeName(inheritedGroupCaseMode())
        let menu = NSMenu()

        let inheritItem = NSMenuItem(
            title: loc.s("editor.caseMode.inherit", inheritedLabel),
            action: nil,
            keyEquivalent: ""
        )
        inheritItem.representedObject = ""
        menu.addItem(inheritItem)

        let modes: [CaseMatchingMode] = [.caseSensitive, .ignoreCase, .adaptToCase]
        for mode in modes {
            let item = NSMenuItem(
                title: localizedCaseModeName(mode),
                action: nil,
                keyEquivalent: ""
            )
            item.representedObject = mode.rawValue
            menu.addItem(item)
        }
        caseModePopup.menu = menu

        if let override, let index = modes.firstIndex(of: override) {
            caseModePopup.selectItem(at: index + 1)
        } else {
            caseModePopup.selectItem(at: 0)
        }
    }

    @objc private func caseModePopupChanged() {
        refreshCaseModeInheritedBadge()
        triggerDidChange()
    }

    func refreshCaseModeInheritedBadge() {
        caseModeInheritedBadge.isHidden = selectedCaseModeOverride != nil
    }

    var selectedCaseModeOverride: CaseMatchingMode? {
        guard let raw = caseModePopup.selectedItem?.representedObject as? String,
              !raw.isEmpty else {
            return nil
        }
        return CaseMatchingMode(rawValue: raw)
    }

    func inheritedGroupCaseMode() -> CaseMatchingMode {
        if let group = selectedGroup, let groupMode = group.caseMode {
            return groupMode
        }
        if let seed {
            return seed.legacyCaseMode
        }
        // §5: default Case Sensitive for new snippets in groups without a group case mode.
        return .caseSensitive
    }

    func effectiveCaseModeForDraft() -> CaseMatchingMode {
        selectedCaseModeOverride ?? inheritedGroupCaseMode()
    }

    func localizedCaseModeName(_ mode: CaseMatchingMode) -> String {
        switch mode {
        case .caseSensitive:
            return loc.s("groupeditor.caseMode.caseSensitive")
        case .ignoreCase:
            return loc.s("groupeditor.caseMode.ignoreCase")
        case .adaptToCase:
            return loc.s("groupeditor.caseMode.adaptToCase")
        }
    }

    func configureAITransformPopup(selectedRaw: String) {
        aiTransformPopup.translatesAutoresizingMaskIntoConstraints = false
        aiTransformPopup.pullsDown = false
        aiTransformPopup.dtBindFont(style: .footnote, weight: .medium)
        aiTransformPopup.setAccessibilityLabel(loc.s("editor.aiTransform"))

        let menu = NSMenu()
        let none = NSMenuItem(title: loc.s("editor.aiTransform.none"), action: nil, keyEquivalent: "")
        none.representedObject = ""
        menu.addItem(none)
        for kind in AITransformKind.allCases {
            let item = NSMenuItem(title: loc.s(kind.localizationKey), action: nil, keyEquivalent: "")
            item.representedObject = kind.rawValue
            menu.addItem(item)
        }
        aiTransformPopup.menu = menu
        aiTransformPopup.target = self
        aiTransformPopup.action = #selector(aiTransformPopupChanged)

        let key = selectedRaw.lowercased()
        if key.isEmpty {
            aiTransformPopup.selectItem(at: 0)
        } else if let kind = AITransformKind.named(key),
                  let idx = AITransformKind.allCases.firstIndex(of: kind) {
            aiTransformPopup.selectItem(at: idx + 1)
        } else {
            aiTransformPopup.selectItem(at: 0)
        }
    }

    @objc func aiTransformPopupChanged() {
        updateAITransformUI()
        if let kind = selectedAITransformKind, kind != .custom {
            announcement(loc.s("editor.aiTransform.hint", loc.s(kind.localizationKey)))
        }
        dispatch(.aiTransformChanged)
    }

    var selectedAITransform: String {
        (aiTransformPopup.selectedItem?.representedObject as? String) ?? ""
    }

    var selectedAITransformKind: AITransformKind? {
        AITransformKind.named(selectedAITransform)
    }

    var isBuiltInAITransform: Bool {
        guard let kind = selectedAITransformKind else { return false }
        return kind != .custom
    }

    var isCustomAITransform: Bool {
        selectedAITransformKind == .custom
    }

    /// Banner that replaces the text composer while a built-in AI transform is active.
    func makeAITransformBanner() -> NSView {
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        container.translatesAutoresizingMaskIntoConstraints = false
        container.isHidden = true

        aiTransformIconView.translatesAutoresizingMaskIntoConstraints = false
        aiTransformIconView.image = DevTypeTheme.tintedSymbol(
            "sparkles",
            size: 20,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )
        aiTransformIconView.imageScaling = .scaleProportionallyUpOrDown
        aiTransformIconView.dtSetAccessibilityElement(false)

        aiTransformTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        aiTransformTitleLabel.lineBreakMode = .byTruncatingTail
        aiTransformTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        aiTransformTitleLabel.setAccessibilityRole(NSAccessibility.Role.staticText)

        aiTransformHintLabel.translatesAutoresizingMaskIntoConstraints = false
        aiTransformHintLabel.maximumNumberOfLines = 3
        aiTransformHintLabel.lineBreakMode = .byWordWrapping
        aiTransformHintLabel.cell?.wraps = true
        aiTransformHintLabel.cell?.isScrollable = false
        aiTransformHintLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 40 - 64
        aiTransformHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        aiTransformHintLabel.setAccessibilityRole(NSAccessibility.Role.staticText)

        let textStack = NSStackView(views: [aiTransformTitleLabel, aiTransformHintLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 4
        textStack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(aiTransformIconView)
        container.addSubview(textStack)

        NSLayoutConstraint.activate([
            aiTransformIconView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            aiTransformIconView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            aiTransformIconView.widthAnchor.constraint(equalToConstant: 24),
            aiTransformIconView.heightAnchor.constraint(equalToConstant: 24),

            textStack.leadingAnchor.constraint(equalTo: aiTransformIconView.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            textStack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        return container
    }

    func updateAITransformUI() {
        if let kind = selectedAITransformKind, kind != .custom {
            let kindName = loc.s(kind.localizationKey)
            let hint = loc.s("editor.aiTransform.hint", kindName)
            aiTransformTitleLabel.stringValue = kindName
            aiTransformHintLabel.stringValue = hint
            aiTransformHintLabel.setAccessibilityValue(hint)
            aiTransformBanner?.setAccessibilityLabel(kindName)
            aiTransformBanner?.setAccessibilityValue(hint)
            stopAuditionSpeechIfNeeded()
            suggestionTask?.cancel()
            suggestionTask = nil
        }

        if isCustomAITransform {
            let customLabel = loc.s("ai.panel.customPrompt")
            replacementCaption?.stringValue = customLabel
            replacementView.setAccessibilityLabel(customLabel)
        } else if isBuiltInAITransform {
            replacementCaption?.stringValue = loc.s("editor.aiTransform")
            replacementView.setAccessibilityLabel(loc.s("ax.editor.replacement"))
        } else {
            replacementCaption?.stringValue = loc.s("editor.replacement")
            replacementView.setAccessibilityLabel(loc.s("ax.editor.replacement"))
        }

        updateComposerModeUI()
        refreshPreview()
        rebuildKeyViewLoop()
    }

    func updateComposerModeUI() {
        let showAIBanner = isBuiltInAITransform
        let showImageBar = !showAIBanner && !isCustomAITransform && hasImage
        let showEditor = !showAIBanner && !showImageBar

        if let aiTransformBanner { setViewVisibility(aiTransformBanner, isHidden: !showAIBanner) }
        if let imagePreviewBar { setViewVisibility(imagePreviewBar, isHidden: !showImageBar) }
        if let editorContainer { setViewVisibility(editorContainer, isHidden: !showEditor) }
        if let macroButton { setViewVisibility(macroButton, isHidden: !showEditor) }
        if let fillInButton { setViewVisibility(fillInButton, isHidden: !showEditor) }
        if let imageButton { setViewVisibility(imageButton, isHidden: !showEditor || isCustomAITransform || isRichTextMode) }
        syncFillInTokenBar()
    }

    var selectedGroupID: UUID? {
        guard let raw = groupPopup.selectedItem?.representedObject as? String else { return groups.first?.id }
        return UUID(uuidString: raw) ?? groups.first?.id
    }

    /// Preview strip that replaces the text editor while an image is attached.
    func makeImagePreviewBar() -> NSView {
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        imagePreviewView.translatesAutoresizingMaskIntoConstraints = false
        imagePreviewView.imageScaling = .scaleProportionallyUpOrDown
        // §4: labelled in `updateImageUI()` once the file name is known.
        imagePreviewView.setAccessibilityRole(NSAccessibility.Role.image)

        imageNameLabel.translatesAutoresizingMaskIntoConstraints = false
        imageNameLabel.lineBreakMode = .byTruncatingMiddle
        // A file name is user data too; it sits between the thumbnail and the Remove button.
        imageNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hintLabel = DevTypeTheme.makeLabel(
            loc.s("editor.image.attached"),
            style: .tiny,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.maximumNumberOfLines = 2

        let removeButton = ThemedButton(
            background: { DevTypeTheme.accent.withAlphaComponent(0.16) },
            cornerRadius: 6
        )
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.isBordered = false
        removeButton.setThemedAttributedTitle(
            loc.s("editor.image.remove"),
            style: .tiny,
            weight: .semibold,
            color: { DevTypeTheme.accentBright }
        )
        removeButton.target = self
        removeButton.action = #selector(removeImage(_:))
        removeButton.setAccessibilityRole(NSAccessibility.Role.button)
        removeButton.setAccessibilityLabel(loc.s("editor.image.remove"))
        removeImageButton = removeButton

        container.addSubview(imagePreviewView)
        container.addSubview(imageNameLabel)
        container.addSubview(hintLabel)
        container.addSubview(removeButton)

        removeButton.dtBindHeight(base: 22)
        NSLayoutConstraint.activate([
            imagePreviewView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            imagePreviewView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            imagePreviewView.widthAnchor.constraint(equalToConstant: 86),
            imagePreviewView.heightAnchor.constraint(equalToConstant: 86),

            imageNameLabel.leadingAnchor.constraint(equalTo: imagePreviewView.trailingAnchor, constant: 12),
            imageNameLabel.topAnchor.constraint(equalTo: imagePreviewView.topAnchor, constant: 8),
            imageNameLabel.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: -10),

            hintLabel.leadingAnchor.constraint(equalTo: imageNameLabel.leadingAnchor),
            hintLabel.topAnchor.constraint(equalTo: imageNameLabel.bottomAnchor, constant: 3),
            hintLabel.trailingAnchor.constraint(equalTo: imageNameLabel.trailingAnchor),

            removeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            removeButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            removeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
        ])
        return container
    }

    /// Composer: text editor on top, toolbar (macro palette · image · character
    /// count) along the bottom — the layout every chat/post composer trained
    /// users to expect. The macro palette gets a real pill with its ⌘/ hint
    /// baked in instead of an 18pt ghost button hidden in the caption row.
    func makeEditorContainer() -> NSView {
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        let (scroll, _) = FormMultilineTextView.makeScrollableEditor(
            textView: replacementView,
            accessibilityLabel: loc.s("ax.editor.replacement"),
            initialText: seed?.replacementText ?? "",
            fontStyle: .callout,
            fontFamily: .monospaced,
            textContainerInset: NSSize(width: 6, height: 6),
            initialContainerWidth: 400,
            delegate: self,
            beforeTabTraversal: { [weak self] _ in
                self?.advanceToNextPlaceholder() ?? false
            }
        )
        // Snippet bodies legitimately need tab characters: plain Tab inserts one (after
        // stepping through any pending macro placeholders); Control-Tab / Shift-Tab move focus.
        replacementView.plainTabInsertsLiteralTab = true
        replacementScroll = scroll

        let toolbarRule = DevTypeTheme.makeHairline()

        let macro = ComposerPillButton(
            title: loc.s("editor.macros"),
            symbol: "curlybraces",
            shortcut: "⌘⇧/",
            target: self,
            action: #selector(showMacroMenu(_:))
        )
        // ⌘/ is the global Command Palette chord — a Carbon hotkey consumes it
        // system-wide before key-equivalent traversal ever reaches this sheet, so
        // pressing the previously advertised ⌘/ here sprang the search palette
        // over the editor instead. ⇧⌘/ is unclaimed: the accessory app installs
        // no Help menu that could bind ⌘?.
        macro.keyEquivalent = "/"
        macro.keyEquivalentModifierMask = [.command, .shift]
        macro.toolTip = loc.s("editor.hint.macros")
        macro.setAccessibilityHelp(loc.s("editor.hint.macros"))
        macroButton = macro

        let fillIn = ComposerPillButton(
            title: loc.s("editor.fillin"),
            symbol: "text.insert",
            shortcut: nil,
            target: self,
            action: #selector(showFillInBuilder(_:))
        )
        fillIn.toolTip = loc.s("editor.hint.fillin")
        fillIn.setAccessibilityHelp(loc.s("editor.hint.fillin"))
        fillInButton = fillIn

        let image = ComposerPillButton(
            title: loc.s("editor.image.attach"),
            symbol: "photo",
            shortcut: nil,
            target: self,
            action: #selector(chooseImage(_:))
        )

        imageButton = image

        let listen = ComposerPillButton(
            title: loc.s("editor.listen"),
            symbol: "speaker.wave.2",
            shortcut: nil,
            target: self,
            action: #selector(toggleAuditionSpeech(_:))
        )
        listen.toolTip = loc.s("editor.listen.help")
        listen.setAccessibilityHelp(loc.s("editor.listen.help"))
        listenButton = listen

        charCountLabel.translatesAutoresizingMaskIntoConstraints = false
        charCountLabel.lineBreakMode = .byTruncatingTail
        charCountLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let mdBar = makeMarkdownToolbar()
        let mdRule = DevTypeTheme.makeHairline()
        mdRule.isHidden = true
        markdownBar = mdBar
        markdownBarRule = mdRule
        let mdHeight = mdBar.heightConstraint
        markdownBarHeightConstraint = mdHeight

        let rtBar = makeRichTextToolbar()
        let rtRule = DevTypeTheme.makeHairline()
        rtRule.isHidden = true
        richTextBar = rtBar
        richTextBarRule = rtRule
        let rtHeight = rtBar.heightConstraint
        richTextBarHeightConstraint = rtHeight

        let rtfdBanner = makeRTFDLoadBanner()
        rtfdLoadBanner = rtfdBanner
        let rtfdBannerTop = rtfdBanner.topAnchor.constraint(equalTo: rtRule.bottomAnchor, constant: 0)
        rtfdLoadBannerTopConstraint = rtfdBannerTop
        let rtfdBannerHeight = rtfdBanner.heightAnchor.constraint(equalToConstant: 0)
        rtfdLoadBannerHeightConstraint = rtfdBannerHeight

        let rtBanner = makeRichTextBanner()
        let rtBannerRule = DevTypeTheme.makeHairline()
        rtBannerRule.isHidden = true
        richTextBanner = rtBanner
        richTextBannerRule = rtBannerRule
        let rtBannerHeight = rtBanner.heightAnchor.constraint(equalToConstant: 0)
        richTextBannerHeightConstraint = rtBannerHeight

        configureMarkdownPreview()

        container.addSubview(mdBar)
        container.addSubview(mdRule)
        container.addSubview(rtBar)
        container.addSubview(rtRule)
        container.addSubview(rtfdBanner)
        container.addSubview(rtBanner)
        container.addSubview(rtBannerRule)
        container.addSubview(scroll)
        container.addSubview(markdownPreviewView)
        container.addSubview(toolbarRule)
        container.addSubview(macro)
        container.addSubview(fillIn)
        container.addSubview(image)
        container.addSubview(listen)
        container.addSubview(charCountLabel)

        NSLayoutConstraint.activate([
            mdBar.topAnchor.constraint(equalTo: container.topAnchor),
            mdBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            mdBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            mdHeight,

            mdRule.topAnchor.constraint(equalTo: mdBar.bottomAnchor),
            mdRule.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            mdRule.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),

            rtBar.topAnchor.constraint(equalTo: mdRule.bottomAnchor),
            rtBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rtBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            rtHeight,

            rtRule.topAnchor.constraint(equalTo: rtBar.bottomAnchor),
            rtRule.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            rtRule.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),

            rtfdBannerTop,
            rtfdBanner.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            rtfdBanner.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            rtfdBannerHeight,

            rtBanner.topAnchor.constraint(equalTo: rtfdBanner.bottomAnchor),
            rtBanner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rtBanner.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            rtBannerHeight,

            rtBannerRule.topAnchor.constraint(equalTo: rtBanner.bottomAnchor),
            rtBannerRule.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            rtBannerRule.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),

            scroll.topAnchor.constraint(equalTo: rtBannerRule.bottomAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: toolbarRule.topAnchor, constant: -2),

            markdownPreviewView.topAnchor.constraint(equalTo: scroll.topAnchor),
            markdownPreviewView.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            markdownPreviewView.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            markdownPreviewView.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),

            toolbarRule.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            toolbarRule.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            toolbarRule.bottomAnchor.constraint(equalTo: macro.topAnchor, constant: -5),

            macro.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            macro.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),

            fillIn.leadingAnchor.constraint(equalTo: macro.trailingAnchor, constant: 6),
            fillIn.centerYAnchor.constraint(equalTo: macro.centerYAnchor),

            image.leadingAnchor.constraint(equalTo: fillIn.trailingAnchor, constant: 6),
            image.centerYAnchor.constraint(equalTo: macro.centerYAnchor),

            listen.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            listen.centerYAnchor.constraint(equalTo: macro.centerYAnchor),

            charCountLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            charCountLabel.centerYAnchor.constraint(equalTo: macro.centerYAnchor),
            // The count had no relation to the pills beside it; a long localized count in a
            // narrow slot would have been drawn straight through the Listen button.
            charCountLabel.leadingAnchor.constraint(greaterThanOrEqualTo: listen.trailingAnchor, constant: 8)
        ])
        return container
    }

    /// Inline collapsing warning banner inside `editorContainer` shown when an existing `.rtfd`
    /// package fails to load, locking the body to read-only and offering a Retry action.
    func makeRTFDLoadBanner() -> NSView {
        let banner = ThemedSurfaceView(
            background: { DevTypeTheme.accent.withAlphaComponent(0.10) },
            border: { DevTypeTheme.accent.withAlphaComponent(0.28) },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.tintedSymbol(
            "exclamationmark.triangle",
            size: 12,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.dtSetAccessibilityElement(false)

        let message = loc.s("editor.richtext.loadFailed")
        rtfdLoadBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        rtfdLoadBannerLabel.stringValue = message
        rtfdLoadBannerLabel.maximumNumberOfLines = 2
        rtfdLoadBannerLabel.lineBreakMode = .byWordWrapping
        rtfdLoadBannerLabel.cell?.wraps = true
        rtfdLoadBannerLabel.cell?.isScrollable = false
        rtfdLoadBannerLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 40 - 16 - 118
        rtfdLoadBannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rtfdLoadBannerLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        rtfdLoadBannerLabel.setAccessibilityLabel(loc.s("ax.editor.rtfdLoadWarning"))
        rtfdLoadBannerLabel.setAccessibilityValue(message)

        let retryButton = ThemedButton(
            background: { DevTypeTheme.accent.withAlphaComponent(0.16) },
            cornerRadius: 6
        )
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.isBordered = false
        retryButton.setThemedAttributedTitle(
            loc.s("editor.richtext.retry"),
            style: .tiny,
            weight: .semibold,
            color: { DevTypeTheme.accentBright }
        )
        retryButton.target = self
        retryButton.action = #selector(retryRTFDLoad(_:))
        retryButton.setAccessibilityRole(NSAccessibility.Role.button)
        retryButton.setAccessibilityLabel(loc.s("editor.richtext.retry"))
        retryButton.setContentHuggingPriority(.required, for: .horizontal)
        retryButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        retryButton.dtBindHeight(base: 20)
        rtfdLoadRetryButton = retryButton

        banner.addSubview(icon)
        banner.addSubview(rtfdLoadBannerLabel)
        banner.addSubview(retryButton)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 9),
            icon.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 13),
            icon.heightAnchor.constraint(equalToConstant: 13),

            rtfdLoadBannerLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            rtfdLoadBannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: retryButton.leadingAnchor, constant: -8),
            rtfdLoadBannerLabel.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            retryButton.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -8),
            retryButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            retryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 56)
        ])
        return banner
    }

    /// Inline collapsing validation strip attached directly beneath `editorContainer` for
    /// replacement body and custom AI instruction errors.
    func makeBodyErrorStrip() -> NSView {
        let strip = ThemedSurfaceView(
            background: { DevTypeTheme.accent.withAlphaComponent(0.10) },
            border: { DevTypeTheme.accent.withAlphaComponent(0.28) },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        strip.translatesAutoresizingMaskIntoConstraints = false
        strip.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.tintedSymbol(
            "exclamationmark.circle",
            size: 12,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.dtSetAccessibilityElement(false)

        bodyErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyErrorLabel.maximumNumberOfLines = 2
        bodyErrorLabel.lineBreakMode = .byWordWrapping
        bodyErrorLabel.cell?.wraps = true
        bodyErrorLabel.cell?.isScrollable = false
        bodyErrorLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 40 - 34
        bodyErrorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bodyErrorLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        bodyErrorLabel.setAccessibilityLabel(loc.s("ax.editor.bodyError"))

        strip.addSubview(icon)
        strip.addSubview(bodyErrorLabel)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 9),
            icon.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 13),
            icon.heightAnchor.constraint(equalToConstant: 13),

            bodyErrorLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            bodyErrorLabel.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -9),
            bodyErrorLabel.centerYAnchor.constraint(equalTo: strip.centerYAnchor)
        ])
        return strip
    }

    /// Inline collapsing validation strip attached directly beneath `chipsScroll` for
    /// custom tag rule errors.
    func makeTagErrorStrip() -> NSView {
        let strip = ThemedSurfaceView(
            background: { DevTypeTheme.accent.withAlphaComponent(0.10) },
            border: { DevTypeTheme.accent.withAlphaComponent(0.28) },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        strip.translatesAutoresizingMaskIntoConstraints = false
        strip.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.tintedSymbol(
            "exclamationmark.circle",
            size: 12,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.dtSetAccessibilityElement(false)

        tagErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        tagErrorLabel.maximumNumberOfLines = 2
        tagErrorLabel.lineBreakMode = .byWordWrapping
        tagErrorLabel.cell?.wraps = true
        tagErrorLabel.cell?.isScrollable = false
        tagErrorLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 40 - 34
        tagErrorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tagErrorLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        tagErrorLabel.setAccessibilityLabel(loc.s("ax.editor.tagError"))

        strip.addSubview(icon)
        strip.addSubview(tagErrorLabel)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 9),
            icon.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 13),
            icon.heightAnchor.constraint(equalToConstant: 13),

            tagErrorLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            tagErrorLabel.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -9),
            tagErrorLabel.centerYAnchor.constraint(equalTo: strip.centerYAnchor)
        ])
        return strip
    }
}
