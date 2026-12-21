import AppKit
import ExpanderEngine

/// §14: Dedicated Keyboard Shortcuts Reference Panel.
///
/// Gives users a centralized, searchable directory of all app shortcuts
/// across Global, Manager, Palette, AI, Dictation, and Editor surfaces.
final class ShortcutReferenceWindowController: NSWindowController {
    static let shared = ShortcutReferenceWindowController()

    private init() {
        let vc = ShortcutReferenceViewController()
        let window = NSWindow(contentViewController: vc)
        window.title = LocalizationManager.shared.s("shortcuts.window.title")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 580, height: 480))
        window.minSize = NSSize(width: 480, height: 360)
        DevTypeTheme.styleWindow(window, title: LocalizationManager.shared.s("shortcuts.window.title"))
        window.center()
        window.isReleasedWhenClosed = false
        window.initialFirstResponder = vc.searchField
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func show() {
        let controller = shared.window?.contentViewController as? ShortcutReferenceViewController
        controller?.refreshLocalization()
        AppActivationPolicyCoordinator.shared.trackWindow(shared.window)
        WindowOrdering.makeKeyAndOrderFront(shared.window, context: "Shortcuts")
        controller?.focusSearchField()
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct ShortcutReferenceEntry: Equatable {
    let section: String
    let title: String
    let keyCaps: [String]
    let note: String?
}

/// Immutable search result so an unmatched query is a deliberate, testable UI state rather than
/// an unexplained blank table.
struct ShortcutReferenceProjection: Equatable {
    let entries: [ShortcutReferenceEntry]

    init(entries candidates: [ShortcutReferenceEntry], query: String) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            entries = candidates
            return
        }
        entries = candidates.filter {
            TokenizedFilter.matches(query: needle, fields: [
                $0.title,
                $0.section,
                $0.keyCaps.joined(separator: " "),
                $0.note ?? ""
            ])
        }
    }

    var showsEmptyState: Bool { entries.isEmpty }
}

enum ShortcutReferenceCatalog {
    static func make(
        loc: LocalizationManager,
        inlineSearch: DevTypeShortcut?,
        aiPalette: DevTypeShortcut?,
        voice: DevTypeShortcut?,
        speakSelection: DevTypeShortcut? = HotkeyPreferences.speakSelectionShortcut,
        pauseResumeSpeech: DevTypeShortcut? = HotkeyPreferences.pauseResumeSpeechShortcut,
        toggleExpansion: DevTypeShortcut? = HotkeyPreferences.toggleExpansionShortcut,
        toggleMuteFrontmostApp: DevTypeShortcut? = HotkeyPreferences.toggleMuteFrontmostAppShortcut,
        newSnippetFromSelection: DevTypeShortcut? = HotkeyPreferences.newSnippetFromSelectionShortcut,
        newSnippetFromClipboard: DevTypeShortcut? = HotkeyPreferences.newSnippetFromClipboardShortcut,
        editLastExpandedSnippet: DevTypeShortcut? = HotkeyPreferences.editLastExpandedSnippetShortcut,
        cancelActiveTask: DevTypeShortcut? = HotkeyPreferences.cancelActiveTaskShortcut,
        focusActivityHUD: DevTypeShortcut? = HotkeyPreferences.focusActivityHUDShortcut
    ) -> [ShortcutReferenceEntry] {
        let noneCap = [loc.s("shortcut.none")]
        return [
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.search"), keyCaps: inlineSearch?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.ai"), keyCaps: aiPalette?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.dictation"), keyCaps: voice?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.speakSelection"), keyCaps: speakSelection?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.pauseResumeSpeech"), keyCaps: pauseResumeSpeech?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.toggleExpansion"), keyCaps: toggleExpansion?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.toggleMuteFrontmostApp"), keyCaps: toggleMuteFrontmostApp?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.newSnippetFromSelection"), keyCaps: newSnippetFromSelection?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.newSnippetFromClipboard"), keyCaps: newSnippetFromClipboard?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.editLastExpandedSnippet"), keyCaps: editLastExpandedSnippet?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.cancelActiveTask"), keyCaps: cancelActiveTask?.keyCaps ?? noneCap, note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.global"), title: loc.s("home.hotkeys.focusActivityHUD"), keyCaps: focusActivityHUD?.keyCaps ?? noneCap, note: nil),

            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("common.edit"), keyCaps: ["↩"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("manager.context.duplicate"), keyCaps: ["⌘", "D"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("manager.context.delete"), keyCaps: ["⌫"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("edit.undo"), keyCaps: ["⌘", "Z"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("edit.redo"), keyCaps: ["⇧", "⌘", "Z"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("manager.bulk.selectAll"), keyCaps: ["⌘", "A"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("manager.group.addSubgroup"), keyCaps: ["⇧", "⌘", "N"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.manager"), title: loc.s("manager.moveToGroup"), keyCaps: ["⌃", "⌘", "M"], note: nil),

            ShortcutReferenceEntry(section: loc.s("shortcuts.section.palette"), title: loc.s("search.hint.navigate"), keyCaps: ["↑", "↓"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.palette"), title: loc.s("search.hint.expand"), keyCaps: ["↩"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.palette"), title: loc.s("search.hint.jump"), keyCaps: ["⌘", "1…9"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.palette"), title: loc.s("palette.section.commands"), keyCaps: [">"], note: loc.s("shortcuts.note.commandPrefix")),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.palette"), title: loc.s("palette.math.title"), keyCaps: ["="], note: loc.s("shortcuts.note.mathPrefix")),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.palette"), title: loc.s("search.hint.close"), keyCaps: ["⎋"], note: nil),

            ShortcutReferenceEntry(section: loc.s("shortcuts.section.ai"), title: loc.s("ai.preview.action.replace"), keyCaps: ["↩"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.ai"), title: loc.s("ai.preview.replaceAndCopy"), keyCaps: ["⌥", "↩"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.ai"), title: loc.s("common.copy"), keyCaps: ["⌘", "C"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.ai"), title: loc.s("common.retry"), keyCaps: ["⌘", "R"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.ai"), title: loc.s("common.cancel"), keyCaps: ["⎋"], note: nil),

            ShortcutReferenceEntry(section: loc.s("shortcuts.section.editor"), title: loc.s("editor.save"), keyCaps: ["⌘", "↩"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.editor"), title: loc.s("editor.macroGuide"), keyCaps: ["⇧", "⌘", "/"], note: loc.s("shortcuts.note.dynamicMacro")),

            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("menu.preferences"), keyCaps: ["⌘", ","], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("menu.manage"), keyCaps: ["⇧", "⌘", "M"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("menu.recovery"), keyCaps: ["⇧", "⌘", "P"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("menu.diagnostics"), keyCaps: ["⇧", "⌘", "D"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("mainMenu.closeWindow"), keyCaps: ["⌘", "W"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("mainMenu.minimize"), keyCaps: ["⌘", "M"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("mainMenu.hideApp"), keyCaps: ["⌘", "H"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("mainMenu.hideOthers"), keyCaps: ["⌥", "⌘", "H"], note: nil),
            ShortcutReferenceEntry(section: loc.s("shortcuts.section.appAndWindow"), title: loc.s("menu.quit"), keyCaps: ["⌘", "Q"], note: nil)
        ]
    }
}

final class ShortcutReferenceViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {

    private let loc: LocalizationManager
    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    let focusManager = WindowFocusManager()
    let searchField = DevTypeTheme.makeSearchField()
    let tableView = NSTableView()
    var searchFieldHandoff: SearchFieldTableHandoffDelegate?
    private let headerLabel = DevTypeTheme.makeLabel(
        "",
        style: .title3, weight: .bold,
        color: DevTypeTheme.textPrimary
    )
    private let emptyState = NSView()
    private let emptyTitleLabel = DevTypeTheme.makeLabel(
        "",
        style: .body, weight: .semibold,
        color: DevTypeTheme.textSecondary
    )
    private let emptyHintLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textTertiary
    )
    private var openHotkeysButton: CapsuleButton?
    private var allShortcuts: [ShortcutReferenceEntry] = []
    private var filteredShortcuts: [ShortcutReferenceEntry] = []
    private var languageObserver: NSObjectProtocol?

    init(
        localization: LocalizationManager = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator()
    ) {
        self.loc = localization
        self.announcementCoordinator = announcementCoordinator
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })
        root.onPerformKeyEquivalent = { [weak self] event in
            guard let self else { return false }
            return KeyboardNavigation.handleSearchShortcut(event, searchField: self.searchField)
        }

        headerLabel.stringValue = loc.s("shortcuts.window.title")
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = loc.s("shortcuts.search")
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.setAccessibilityLabel(loc.s("shortcuts.search"))

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 38)
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("shortcutCol")))
        tableView.setAccessibilityLabel(loc.s("shortcuts.window.title"))
        scroll.documentView = tableView

        let handoff = SearchFieldTableHandoffDelegate(
            searchField: searchField,
            tableView: tableView,
            onClearSearch: { [weak self] in self?.searchChanged() },
            onEmptyEscape: { [weak self] in self?.cancelOperation(nil) }
        )
        searchFieldHandoff = handoff
        searchField.delegate = handoff

        let openHotkeysBtn = CapsuleButton(
            title: loc.s("prefs.tab.hotkeys"),
            symbol: "keyboard",
            style: .secondary,
            target: self,
            action: #selector(openHotkeysPrefs)
        )
        openHotkeysBtn.translatesAutoresizingMaskIntoConstraints = false
        openHotkeysButton = openHotkeysBtn

        root.addSubview(headerLabel)
        root.addSubview(searchField)
        root.addSubview(openHotkeysBtn)
        root.addSubview(scroll)
        setupEmptyState(in: root, over: scroll)

        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            headerLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

            openHotkeysBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            openHotkeysBtn.centerYAnchor.constraint(equalTo: headerLabel.centerYAnchor),

            searchField.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        buildShortcutsCatalog()
        filteredShortcuts = allShortcuts
        // The data source was attached before the catalog existed; reload so the table's row
        // count is current before first display (Command-F/Down handoff selects row 0).
        tableView.reloadData()
        view = root
        configureFocusManager()
    }

    private func focusSections() -> [[NSView]] {
        var controls: [NSView] = [searchField]
        if !filteredShortcuts.isEmpty {
            controls.append(tableView)
        }
        if let openHotkeysButton {
            controls.append(openHotkeysButton)
        }
        return [controls]
    }

    private func configureFocusManager() {
        focusManager.configure(
            window: view.window,
            rootView: view,
            preferredInitialFirstResponder: { [weak self] in
                self?.searchField
            },
            sectionsProvider: { [weak self] in
                self?.focusSections() ?? []
            }
        )
    }

    func focusSearchField() {
        _ = KeyboardNavigation.focusSearchField(searchField)
    }

    override func cancelOperation(_ sender: Any?) {
        if !searchField.stringValue.isEmpty {
            searchField.stringValue = ""
            searchChanged()
            return
        }
        view.window?.close()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshLocalization()
        if languageObserver == nil {
            languageObserver = NotificationCenter.default.addObserver(
                forName: .devTypeLanguageChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refreshLocalization()
            }
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        configureFocusManager()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        announcementCoordinator.reset(clearHistory: true)
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
            self.languageObserver = nil
        }
    }

    deinit {
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
        }
    }

    private func setupEmptyState(in root: NSView, over scroll: NSScrollView) {
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.symbol(
            "keyboard.badge.ellipsis",
            size: 25,
            weight: .light,
            color: DevTypeTheme.accent.withAlphaComponent(0.7)
        )
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.dtSetAccessibilityElement(false)

        emptyTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyHintLabel.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: [icon, emptyTitleLabel, emptyHintLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        emptyState.addSubview(stack)
        emptyState.dtSetAccessibilityElement(true)
        emptyState.setAccessibilityRole(.group)
        root.addSubview(emptyState)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: emptyState.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyState.centerYAnchor),
            emptyState.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: scroll.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scroll.bottomAnchor)
        ])
        refreshEmptyStateLocalization()
    }

    func refreshLocalization() {
        guard isViewLoaded else { return }
        headerLabel.stringValue = loc.s("shortcuts.window.title")
        searchField.placeholderString = loc.s("shortcuts.search")
        searchField.setAccessibilityLabel(loc.s("shortcuts.search"))
        tableView.setAccessibilityLabel(loc.s("shortcuts.window.title"))
        openHotkeysButton?.title = loc.s("prefs.tab.hotkeys")
        refreshEmptyStateLocalization()
        if let window = view.window {
            DevTypeTheme.styleWindow(window, title: loc.s("shortcuts.window.title"))
        }
        buildShortcutsCatalog()
        applyProjection(
            ShortcutReferenceProjection(
                entries: allShortcuts,
                query: searchField.stringValue
            ),
            announce: false
        )
    }

    private func refreshEmptyStateLocalization() {
        emptyTitleLabel.stringValue = loc.s("shortcuts.empty")
        emptyHintLabel.stringValue = loc.s("shortcuts.emptyHint")
        emptyState.setAccessibilityLabel(loc.s("shortcuts.empty"))
        emptyState.setAccessibilityHelp(loc.s("shortcuts.emptyHint"))
    }

    private func buildShortcutsCatalog() {
        allShortcuts = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: HotkeyPreferences.inlineSearchShortcut,
            aiPalette: HotkeyPreferences.aiPaletteShortcut,
            voice: HotkeyPreferences.voiceShortcut,
            speakSelection: HotkeyPreferences.speakSelectionShortcut,
            pauseResumeSpeech: HotkeyPreferences.pauseResumeSpeechShortcut,
            toggleExpansion: HotkeyPreferences.toggleExpansionShortcut,
            toggleMuteFrontmostApp: HotkeyPreferences.toggleMuteFrontmostAppShortcut,
            newSnippetFromSelection: HotkeyPreferences.newSnippetFromSelectionShortcut,
            newSnippetFromClipboard: HotkeyPreferences.newSnippetFromClipboardShortcut,
            editLastExpandedSnippet: HotkeyPreferences.editLastExpandedSnippetShortcut,
            cancelActiveTask: HotkeyPreferences.cancelActiveTaskShortcut,
            focusActivityHUD: HotkeyPreferences.focusActivityHUDShortcut
        )
    }

    @objc private func searchChanged() {
        applyProjection(
            ShortcutReferenceProjection(
                entries: allShortcuts,
                query: searchField.stringValue
            ),
            announce: true
        )
    }

    private func applyProjection(_ projection: ShortcutReferenceProjection, announce: Bool) {
        filteredShortcuts = projection.entries
        tableView.reloadData()
        emptyState.isHidden = !projection.showsEmptyState
        if projection.showsEmptyState {
            tableView.deselectAll(nil)
        }
        focusManager.rebuildNow()
        guard announce else { return }
        if projection.showsEmptyState {
            let title = emptyTitleLabel.stringValue
            let hint = emptyHintLabel.stringValue
            let emptyAnnouncement = hint.isEmpty ? title : "\(title). \(hint)"
            announcementCoordinator.announceCoalesced(emptyAnnouncement)
        } else {
            announcementCoordinator.announceCoalesced(
                VoiceOverAnnouncementCoordinator.resultsCountMessage(
                    projection.entries.count,
                    localization: loc
                )
            )
        }
    }

    @objc private func openHotkeysPrefs() {
        view.window?.close()
        // Nil keeps a manager a previous open installed; it does not clear one.
        PreferencesWindowController.shared.show(tab: .hotkeys, hotkeyManager: nil)
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredShortcuts.count
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        RoundedSelectionRowView.dequeue(from: tableView, owner: self)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredShortcuts.indices.contains(row) else { return nil }
        let item = filteredShortcuts[row]

        let cell = NSTableCellView()
        let titleLabel = DevTypeTheme.makeLabel(item.title, style: .footnote, weight: .medium, color: DevTypeTheme.textPrimary)
        let sectionBadge = DevTypeTheme.makeLabel(item.section, style: .tiny, color: DevTypeTheme.textTertiary)

        let leftStack = NSStackView(views: [titleLabel, sectionBadge])
        leftStack.orientation = .horizontal
        leftStack.spacing = 8
        leftStack.alignment = .centerY
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let capsStack = NSStackView()
        capsStack.orientation = .horizontal
        capsStack.spacing = 4
        capsStack.alignment = .centerY
        capsStack.translatesAutoresizingMaskIntoConstraints = false

        for cap in item.keyCaps {
            let capView = KeyCapView(cap)
            capsStack.addArrangedSubview(capView)
        }

        if let note = item.note {
            let noteLabel = DevTypeTheme.makeLabel(note, style: .tiny, color: DevTypeTheme.textTertiary)
            capsStack.addArrangedSubview(noteLabel)
        }

        cell.addSubview(leftStack)
        cell.addSubview(capsStack)

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            leftStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            capsStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            capsStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: capsStack.leadingAnchor, constant: -10)
        ])

        var accessibilityParts = [item.title, item.section, item.keyCaps.joined(separator: " ")]
        if let note = item.note, !note.isEmpty {
            accessibilityParts.append(note)
        }
        cell.dtHideSubviewsFromAccessibility()
        cell.dtApplyAccessibility(
            role: NSAccessibility.Role.row,
            label: accessibilityParts.joined(separator: ", ")
        )

        return cell
    }
}
