import AppKit
import ExpanderEngine

/// Centralizes VoiceOver announcements, alert-banner speech deduplication, and sidebar row
/// accessibility semantics across `SnippetManagerViewController` and
/// `SnippetInspectorPaneController`.
///
/// Mirrors `SecretVaultAccessibilityCoordinator` and `VoiceWindowAccessibilityCoordinator` by
/// routing every spoken announcement through `VoiceOverAnnouncementCoordinator` (and therefore
/// `DevTypeAccessibility.announce`) while keeping `WindowFocusManager` as the single key-view
/// loop owner.
@MainActor
final class SnippetManagerAccessibilityCoordinator {
    enum MutationAnnouncementKind: Equatable {
        case committed(actionName: String)
        case undone(actionName: String)
        case redone(actionName: String)
        case custom(message: String)
    }

    enum SidebarRowKind: Equatable {
        case allSnippets(name: String, count: Int)
        case pinned(name: String, count: Int)
        case tag(name: String, count: Int)
        case group(name: String, count: Int?, enabled: Bool)
    }

    enum SidebarRowSemantics {
        /// Builds the VoiceOver row descriptor for a sidebar outline item.
        ///
        /// Smart views (`All Snippets`, `Pinned`) and tag filters are non-editable views, so
        /// they omit the group edit/delete help text (`help: nil`) and enabled/disabled state.
        /// User groups keep full editable group semantics.
        static func descriptor(
            for kind: SidebarRowKind,
            localization: LocalizationManager = .shared
        ) -> RowAccessibilityDescriptor {
            switch kind {
            case .allSnippets(let name, let count),
                 .pinned(let name, let count):
                return RowAccessibilityDescriptor(
                    role: .row,
                    label: localization.s("ax.sidebar.smartView", name),
                    value: localization.s("ax.groupRow.count", count),
                    help: nil
                )
            case .tag(let name, let count):
                return RowAccessibilityDescriptor(
                    role: .row,
                    label: localization.s("ax.sidebar.tag", name),
                    value: localization.s("ax.groupRow.count", count),
                    help: nil
                )
            case .group(let name, let count, let enabled):
                var value = localization.s(enabled ? "ax.enabled" : "ax.disabled")
                if let count {
                    value += ", " + localization.s("ax.groupRow.count", count)
                }
                return RowAccessibilityDescriptor(
                    role: .row,
                    label: localization.s("ax.groupRow", name),
                    value: value,
                    help: localization.s("ax.groupRow.help")
                )
            }
        }
    }

    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private let localization: LocalizationManager
    private var lastBannerAnnouncements: [ObjectIdentifier: String] = [:]

    init(
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        localization: LocalizationManager = .shared
    ) {
        self.announcementCoordinator = announcementCoordinator
        self.localization = localization
    }

    // MARK: - Alert Banners

    /// Synchronizes an `AccessibleAlertBanner` with VoiceOver announcement deduplication.
    ///
    /// When the banner becomes visible (or its `bannerAnnouncementText` changes while visible),
    /// posts a `.high` priority announcement once. When hidden, clears its deduplication record
    /// so a subsequent appearance is announced again.
    @discardableResult
    func syncAlertBanner(_ banner: AccessibleAlertBanner) -> Bool {
        let bannerID = ObjectIdentifier(banner)
        guard !banner.isHidden,
              let rawText = banner.bannerAnnouncementText else {
            lastBannerAnnouncements.removeValue(forKey: bannerID)
            return false
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastBannerAnnouncements.removeValue(forKey: bannerID)
            return false
        }
        guard lastBannerAnnouncements[bannerID] != trimmed else {
            return false
        }
        lastBannerAnnouncements[bannerID] = trimmed
        announcementCoordinator.announceImmediate(
            trimmed,
            priority: .high,
            deduplicate: false
        )
        return true
    }

    // MARK: - Manager & Inspector Announcements

    /// Announces a committed in-place mutation or Undo/Redo completion at `.medium` priority.
    func announceMutation(_ kind: MutationAnnouncementKind) {
        let message: String
        switch kind {
        case .committed(let actionName):
            let trimmed = actionName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            message = localization.s("ax.announce.manager.mutationCommitted", trimmed)
        case .undone(let actionName):
            let trimmed = actionName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            message = localization.s("ax.announce.manager.undone", trimmed)
        case .redone(let actionName):
            let trimmed = actionName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            message = localization.s("ax.announce.manager.redone", trimmed)
        case .custom(let rawMessage):
            let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            message = trimmed
        }
        announcementCoordinator.announceImmediate(
            message,
            priority: .medium,
            deduplicate: false
        )
    }

    /// Announces showing or hiding the right-hand snippet inspector pane.
    func announceInspectorVisibilityChanged(isVisible: Bool) {
        let key = isVisible ? "ax.announce.inspector.shown" : "ax.announce.inspector.hidden"
        announcementCoordinator.announceImmediate(
            localization.s(key),
            priority: .medium,
            deduplicate: false
        )
    }

    /// Announces an inline validation failure (for example on invalid `Cmd+S`) at `.high` priority.
    func announceValidationError(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        announcementCoordinator.announceImmediate(
            trimmed,
            priority: .high,
            deduplicate: false
        )
    }

    func reset(clearHistory: Bool = false) {
        if clearHistory {
            lastBannerAnnouncements.removeAll()
        }
        announcementCoordinator.reset(clearHistory: clearHistory)
    }
}
