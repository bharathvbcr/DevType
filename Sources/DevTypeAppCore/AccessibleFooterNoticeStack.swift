import AppKit

/// Reusable footer notice stack for `FormModalSheetScaffold` footer accessories.
///
/// Configures managed notice and warning labels for unlimited multi-line wrapping
/// (`maximumNumberOfLines = 0`), updates each label's `preferredMaxLayoutWidth` dynamically
/// in `layout()` without hardcoded panel width math, reacts to `ThemeEngine` text-scale updates,
/// and publishes prioritized, coalesced, deduplicated VoiceOver announcements through
/// `VoiceOverAnnouncementCoordinator` whenever notices or summaries change.
final class AccessibleFooterNoticeStack: NSStackView, ThemeReactive {
    /// A single visible footer notice with its VoiceOver announcement priority.
    struct NoticeItem: Equatable {
        let text: String
        let priority: NSAccessibilityPriorityLevel

        init(_ text: String, priority: NSAccessibilityPriorityLevel = .medium) {
            self.text = text
            self.priority = priority
        }
    }

    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private(set) var noticeLabels: [NSTextField] = []
    private var lastActiveNoticeTexts: [String] = []
    private var lastPublishedSummary: String?

    init(
        labels: [NSTextField] = [],
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        spacing: CGFloat = 4
    ) {
        self.announcementCoordinator = announcementCoordinator
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        self.spacing = spacing
        translatesAutoresizingMaskIntoConstraints = false
        setHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        for label in labels {
            addNoticeLabel(label)
        }
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Registers an existing label with the stack and configures it for unlimited wrapping.
    @discardableResult
    func addNoticeLabel(_ label: NSTextField) -> NSTextField {
        configureWrapping(for: label)
        if !noticeLabels.contains(where: { $0 === label }) {
            noticeLabels.append(label)
            addArrangedSubview(label)
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor).isActive = true
        }
        updatePreferredMaxLayoutWidths()
        return label
    }

    /// Creates, configures, and appends a new wrapping notice label using `DevTypeTheme`.
    @discardableResult
    func makeNoticeLabel(
        style: DevTypeTextStyle = .caption2,
        weight: NSFont.Weight = .medium,
        color: NSColor = DevTypeTheme.statusOrange
    ) -> NSTextField {
        let label = DevTypeTheme.makeLabel(
            "",
            style: style,
            weight: weight,
            color: color,
            wrapping: true
        )
        label.isHidden = true
        return addNoticeLabel(label)
    }

    /// Updates a managed notice label's text, optional color, visibility, and AX value.
    func setNotice(
        _ text: String?,
        on label: NSTextField,
        color: NSColor? = nil
    ) {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let color {
            label.textColor = color
        }
        label.stringValue = trimmed
        label.isHidden = trimmed.isEmpty
        label.setAccessibilityRole(.staticText)
        label.setAccessibilityValue(trimmed)
        label.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// Records the current notices and optional summary as the baseline without speaking.
    ///
    /// Subsequent calls to `publishAnnouncements(...)` will only treat notices that differ from
    /// this baseline as new deltas.
    func recordBaseline(notices: [NoticeItem], summary: String? = nil) {
        lastActiveNoticeTexts = normalizedNotices(from: notices).map(\.text)
        lastPublishedSummary = normalizedText(summary)
    }

    /// Clears tracked announcement history so future notices are announced cleanly.
    func resetAnnouncementState() {
        lastActiveNoticeTexts.removeAll()
        lastPublishedSummary = nil
    }

    /// Compares `notices` (and optional `summary`) against the previously published state and
    /// routes prioritized, coalesced, deduplicated updates through `announcementCoordinator`.
    ///
    /// - Parameters:
    ///   - notices: Currently visible footer notices in display order.
    ///   - summary: Optional accompanying status summary (e.g. match count).
    ///   - announceSummary: When `true`, announces `summary` when it or any notice changes.
    ///     When `false` (for example after an async background scan), only newly added or
    ///     changed notices are spoken.
    ///   - immediate: When `true`, posts via `announceImmediate`; when `false`, coalesces rapid
    ///     updates via `announceCoalesced`.
    /// - Returns: The message queued for announcement, or `nil` when nothing changed.
    @discardableResult
    func publishAnnouncements(
        notices: [NoticeItem],
        summary: String? = nil,
        announceSummary: Bool = false,
        immediate: Bool = false
    ) -> String? {
        let activeNotices = normalizedNotices(from: notices)
        let activeTexts = activeNotices.map(\.text)
        let previousSet = Set(lastActiveNoticeTexts)
        let addedNotices = activeNotices.filter { !previousSet.contains($0.text) }
        let normalizedSummary = normalizedText(summary)
        let summaryChanged = normalizedSummary != lastPublishedSummary

        lastActiveNoticeTexts = activeTexts
        if announceSummary || normalizedSummary != nil {
            lastPublishedSummary = normalizedSummary
        }

        if activeNotices.isEmpty && !announceSummary {
            announcementCoordinator.reset(clearHistory: true)
            return nil
        }

        var parts: [String] = []
        var priority: NSAccessibilityPriorityLevel = .medium

        if announceSummary {
            if !summaryChanged && addedNotices.isEmpty {
                return nil
            }
            if let normalizedSummary {
                parts.append(normalizedSummary)
            }
            for notice in addedNotices {
                parts.append(notice.text)
                if notice.priority.rawValue > priority.rawValue {
                    priority = notice.priority
                }
            }
        } else {
            guard !addedNotices.isEmpty else { return nil }
            for notice in addedNotices {
                parts.append(notice.text)
                if notice.priority.rawValue > priority.rawValue {
                    priority = notice.priority
                }
            }
        }

        let message = Self.joinSentences(parts)
        guard !message.isEmpty else { return nil }

        if immediate {
            announcementCoordinator.announceImmediate(
                message,
                priority: priority,
                deduplicate: true
            )
        } else {
            announcementCoordinator.announceCoalesced(
                message,
                priority: priority,
                deduplicate: true
            )
        }
        return message
    }

    override func layout() {
        updatePreferredMaxLayoutWidths()
        super.layout()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        for label in noticeLabels {
            label.invalidateIntrinsicContentSize()
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func configureWrapping(for label: NSTextField) {
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.usesSingleLineMode = false
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentHuggingPriority(.required, for: .vertical)
        label.setAccessibilityRole(.staticText)
    }

    private func updatePreferredMaxLayoutWidths() {
        let availableWidth = bounds.width
        guard availableWidth > 0 else { return }
        for label in noticeLabels where abs(label.preferredMaxLayoutWidth - availableWidth) > 0.5 {
            label.preferredMaxLayoutWidth = availableWidth
            label.invalidateIntrinsicContentSize()
        }
    }

    private func normalizedText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func normalizedNotices(from notices: [NoticeItem]) -> [NoticeItem] {
        var seen: Set<String> = []
        var result: [NoticeItem] = []
        for notice in notices {
            guard let trimmed = normalizedText(notice.text) else { continue }
            guard seen.insert(trimmed).inserted else { continue }
            result.append(NoticeItem(trimmed, priority: notice.priority))
        }
        return result
    }

    private static func joinSentences(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
            } else if let last = result.last, ".!?".contains(last) {
                result += " " + trimmed
            } else {
                result += ". " + trimmed
            }
        }
        return result
    }
}
