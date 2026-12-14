import AppKit
import ExpanderEngine

/// Pure formatter for Recent Dictations menu item titles.
///
/// Produces bounded, single-line menu titles containing timestamp, delivery state, and either a
/// safely truncated transcript preview or a privacy-preserving character-count label so long
/// transcripts never break menu layout.
struct RecentDictationMenuFormatter {
    static let defaultMaxPreviewLength = 42

    static func title(
        for session: RecoverableVoiceSession,
        now: Date = Date(),
        calendar: Calendar = .current,
        localization loc: LocalizationManager = .shared,
        showsTranscriptPreview: Bool = true,
        maxPreviewLength: Int = defaultMaxPreviewLength
    ) -> String {
        let timestamp = formattedTimestamp(
            for: session.snapshot.createdAt,
            now: now,
            calendar: calendar,
            localization: loc
        )
        let state = loc.s(
            session.isDelivered
                ? "menu.recentDictations.state.delivered"
                : "menu.recentDictations.state.undelivered"
        )
        let text = VoiceRecoveryService.recoveredText(session)
        let summary: String
        if showsTranscriptPreview {
            summary = truncatedPreview(text, maxLength: maxPreviewLength)
        } else {
            summary = loc.s("voice.recovery.characters", text.count)
        }
        return "\(timestamp) · \(state) · \(summary)"
    }

    static func reviewTitle(
        for session: RecoverableVoiceSession,
        now: Date = Date(),
        calendar: Calendar = .current,
        localization loc: LocalizationManager = .shared,
        showsTranscriptPreview: Bool = true,
        maxPreviewLength: Int = defaultMaxPreviewLength
    ) -> String {
        let base = title(
            for: session,
            now: now,
            calendar: calendar,
            localization: loc,
            showsTranscriptPreview: showsTranscriptPreview,
            maxPreviewLength: maxPreviewLength
        )
        return "\(loc.s("menu.recentDictations.review")) · \(base)"
    }

    static func truncatedPreview(_ text: String, maxLength: Int = defaultMaxPreviewLength) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard maxLength > 0 else { return "" }
        guard collapsed.count > maxLength else { return collapsed }
        let prefixLength = max(1, maxLength - 1)
        return String(collapsed.prefix(prefixLength)) + "…"
    }

    private static func formattedTimestamp(
        for date: Date,
        now: Date,
        calendar: Calendar,
        localization loc: LocalizationManager
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: loc.effectiveLanguageCode())
        formatter.calendar = calendar
        formatter.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// Lazily populates the Recent Dictations status-bar submenu on `menuWillOpen(_:)` and handles
/// copy, Option-click / Review, and clearing delivered sessions.
///
/// Kept separate from `AppDelegate` so conforming to `@MainActor` `NSMenuDelegate` does not infer
/// main-actor isolation onto unrelated `AppDelegate` methods.
@MainActor
final class RecentDictationsMenuController: NSObject, NSMenuDelegate {
    static let defaultLimit = 15

    private let recoveryService: VoiceRecoveryService
    private let baseDirectory: URL?
    private let limit: Int
    private let showsTranscriptPreview: () -> Bool
    private let clipboardWriter: (String) -> Bool
    private let openReviewWindow: (String) -> Void
    private let showToast: (String, String, Bool) -> Void
    private let localization: LocalizationManager
    private let currentModifierFlags: () -> NSEvent.ModifierFlags

    private var cachedSessionsByID: [String: RecoverableVoiceSession] = [:]

    init(
        recoveryService: VoiceRecoveryService = .shared,
        baseDirectory: URL? = nil,
        limit: Int = RecentDictationsMenuController.defaultLimit,
        showsTranscriptPreview: @escaping () -> Bool = { true },
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        openReviewWindow: @escaping (String) -> Void = { referenceID in
            RecoveredDictationWindowController.show(referenceID: referenceID, activityEventID: nil)
        },
        showToast: @escaping (String, String, Bool) -> Void = { message, symbol, preempt in
            ToastPanel.show(message, symbol: symbol, preempt: preempt)
        },
        localization: LocalizationManager = .shared,
        currentModifierFlags: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    ) {
        self.recoveryService = recoveryService
        self.baseDirectory = baseDirectory
        self.limit = limit
        self.showsTranscriptPreview = showsTranscriptPreview
        self.clipboardWriter = clipboardWriter
        self.openReviewWindow = openReviewWindow
        self.showToast = showToast
        self.localization = localization
        self.currentModifierFlags = currentModifierFlags
        super.init()
    }

    func menuWillOpen(_ menu: NSMenu) {
        assertMainThread()
        populate(menu)
    }

    func populate(_ menu: NSMenu, now: Date = Date()) {
        assertMainThread()
        menu.removeAllItems()
        cachedSessionsByID.removeAll(keepingCapacity: true)

        let sessions = recoveryService.recentHistorySessions(
            limit: limit,
            baseDirectory: baseDirectory
        )
        if sessions.isEmpty {
            let emptyItem = NSMenuItem(
                title: localization.s("menu.recentDictations.empty"),
                action: nil,
                keyEquivalent: ""
            )
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
            return
        }

        let showPreview = showsTranscriptPreview()
        let tooltip = localization.s("menu.recentDictations.itemTooltip")

        for session in sessions {
            let referenceID = session.id.description
            cachedSessionsByID[referenceID] = session

            let primary = NSMenuItem(
                title: RecentDictationMenuFormatter.title(
                    for: session,
                    now: now,
                    localization: localization,
                    showsTranscriptPreview: showPreview
                ),
                action: #selector(handlePrimaryClick(_:)),
                keyEquivalent: ""
            )
            primary.target = self
            primary.image = DevTypeTheme.menuIcon(
                session.isDelivered ? "checkmark.circle" : "exclamationmark.circle"
            )
            primary.representedObject = referenceID
            primary.toolTip = tooltip
            menu.addItem(primary)

            // Option-click alternate item swaps in place to open the review window.
            let reviewAlternate = NSMenuItem(
                title: RecentDictationMenuFormatter.reviewTitle(
                    for: session,
                    now: now,
                    localization: localization,
                    showsTranscriptPreview: showPreview
                ),
                action: #selector(handleReviewClick(_:)),
                keyEquivalent: ""
            )
            reviewAlternate.target = self
            reviewAlternate.image = DevTypeTheme.menuIcon("doc.text.magnifyingglass")
            reviewAlternate.representedObject = referenceID
            reviewAlternate.isAlternate = true
            reviewAlternate.keyEquivalentModifierMask = [.option]
            menu.addItem(reviewAlternate)
        }

        menu.addItem(NSMenuItem.separator())

        let clearItem = NSMenuItem(
            title: localization.s("menu.recentDictations.clear"),
            action: #selector(handleClearDelivered(_:)),
            keyEquivalent: ""
        )
        clearItem.target = self
        clearItem.image = DevTypeTheme.menuIcon("trash")
        clearItem.isEnabled = sessions.contains(where: \.isDelivered)
        menu.addItem(clearItem)
    }

    @objc func handlePrimaryClick(_ sender: NSMenuItem) {
        guard let referenceID = sender.representedObject as? String else { return }
        if currentModifierFlags().contains(.option) {
            openReviewWindow(referenceID)
            return
        }

        guard let session = resolveSession(referenceID: referenceID) else {
            showToast(
                localization.s("menu.recentDictations.unavailable"),
                "exclamationmark.triangle.fill",
                true
            )
            return
        }
        let text = VoiceRecoveryService.recoveredText(session)
        guard !text.isEmpty else {
            showToast(
                localization.s("menu.recentDictations.unavailable"),
                "exclamationmark.triangle.fill",
                true
            )
            return
        }

        if clipboardWriter(text) {
            showToast(localization.s("menu.recentDictations.copied"), "doc.on.doc.fill", false)
        } else {
            showToast(localization.s("clipboard.write.failed"), "xmark.circle.fill", true)
        }
    }

    @objc func handleReviewClick(_ sender: NSMenuItem) {
        guard let referenceID = sender.representedObject as? String else { return }
        openReviewWindow(referenceID)
    }

    @objc func handleClearDelivered(_ sender: NSMenuItem) {
        // Deleting every delivered session (audio and transcripts) is irreversible: confirm, as
        // the History browser does for its deletes.
        DevTypeAlert.confirm(
            title: localization.s("menu.recentDictations.clear.confirm.title"),
            message: localization.s("menu.recentDictations.clear.confirm.message"),
            confirmTitle: localization.s("menu.recentDictations.clear.confirm.action"),
            destructive: true
        ) { [weak self] in
            self?.clearDeliveredSessions()
        }
    }

    private func clearDeliveredSessions() {
        let removed = recoveryService.discardDeliveredSessions(baseDirectory: baseDirectory)
        cachedSessionsByID = cachedSessionsByID.filter { !$0.value.isDelivered }
        if removed > 0 {
            NotificationCenter.default.post(name: .devTypeDictationHistoryDidChange, object: nil)
            showToast(localization.s("menu.recentDictations.cleared"), "trash", false)
        }
    }

    private func resolveSession(referenceID: String) -> RecoverableVoiceSession? {
        if let cached = cachedSessionsByID[referenceID] {
            return cached
        }
        return recoveryService
            .recentHistorySessions(limit: limit, baseDirectory: baseDirectory)
            .first(where: { $0.id.description == referenceID })
    }
}
