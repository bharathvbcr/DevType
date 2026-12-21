import AppKit
import ExpanderEngine

/// Controls which expansion lifecycle events are spoken to VoiceOver users.
enum VoiceOverFeedbackVerbosity: String, CaseIterable, Equatable, Sendable {
    /// Announce routine expansions, refusals, undo outcomes, Secure Input, and muted-app changes.
    case all
    /// Suppress routine confirmations and background status changes; announce refusals and undos.
    case errorsAndUndoOnly
    /// Disable expansion lifecycle VoiceOver announcements.
    case off

    var localizationKey: String {
        switch self {
        case .all:
            return "prefs.general.voiceOverFeedback.all"
        case .errorsAndUndoOnly:
            return "prefs.general.voiceOverFeedback.errorsAndUndoOnly"
        case .off:
            return "prefs.general.voiceOverFeedback.off"
        }
    }
}

/// Persists the user's VoiceOver expansion feedback verbosity preference in `UserDefaults`.
enum VoiceOverFeedbackPreferences {
    static let verbosityDefaultsKey = "DevTypeVoiceOverFeedbackVerbosity"

    static var verbosity: VoiceOverFeedbackVerbosity {
        get { verbosity(defaults: .standard) }
        set { setVerbosity(newValue, defaults: .standard) }
    }

    static func verbosity(defaults: UserDefaults = .standard) -> VoiceOverFeedbackVerbosity {
        guard let raw = defaults.string(forKey: verbosityDefaultsKey),
              let parsed = VoiceOverFeedbackVerbosity(rawValue: raw) else {
            return .all
        }
        return parsed
    }

    static func setVerbosity(_ value: VoiceOverFeedbackVerbosity, defaults: UserDefaults = .standard) {
        defaults.set(value.rawValue, forKey: verbosityDefaultsKey)
    }
}

/// Bridges typed `ExpanderEngine` lifecycle events to VoiceOver announcements without moving focus
/// or leaking secret snippet payloads, triggers, or clipboard contents.
final class ExpansionAccessibilityAnnouncer {
    static let maxAnnouncedTitleLength = 60

    private let coordinator: VoiceOverAnnouncementCoordinator
    private let localization: LocalizationManager
    private let verbosityProvider: () -> VoiceOverFeedbackVerbosity
    private let refusalCooldown: TimeInterval
    private let now: () -> Date

    private var lastRefusalReason: ExpansionRefusalReason?
    private var lastRefusalAt: Date?

    init(
        coordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        localization: LocalizationManager = .shared,
        verbosityProvider: @escaping () -> VoiceOverFeedbackVerbosity = {
            VoiceOverFeedbackPreferences.verbosity
        },
        refusalCooldown: TimeInterval = 1.0,
        now: @escaping () -> Date = Date.init
    ) {
        self.coordinator = coordinator
        self.localization = localization
        self.verbosityProvider = verbosityProvider
        self.refusalCooldown = refusalCooldown
        self.now = now
    }

    // MARK: - Message formatting (pure, secret-safe)

    /// Returns a bounded, secret-safe confirmation message for a completed expansion.
    ///
    /// Secret snippets always return a generic localized message and never inspect `label`,
    /// `title`, `triggerKeyword`, or `replacementText`. Non-secret snippets use only a bounded
    /// `label` or `title`, falling back to a generic confirmation instead of the trigger or body.
    static func expansionSucceededMessage(
        for snippet: SnippetModel,
        localization: LocalizationManager = .shared
    ) -> String {
        if snippet.isSecret {
            return localization.s("ax.announce.expansion.secretSucceeded")
        }
        if let title = boundedDisplayTitle(for: snippet) {
            return localization.s("ax.announce.expansion.succeededWithTitle", title)
        }
        return localization.s("ax.announce.expansion.succeeded")
    }

    /// Returns a bounded, secret-safe message for an unverified paste delivery (`.postedUnverified`).
    ///
    /// Secret snippets always return a generic localized message and never inspect `label`,
    /// `title`, `triggerKeyword`, or `replacementText`.
    static func expansionPostedUnverifiedMessage(
        for snippet: SnippetModel,
        localization: LocalizationManager = .shared
    ) -> String {
        if snippet.isSecret {
            return localization.s("ax.announce.expansion.secretPostedUnverified")
        }
        if let title = boundedDisplayTitle(for: snippet) {
            return localization.s("ax.announce.expansion.postedUnverifiedWithTitle", title)
        }
        return localization.s("ax.announce.expansion.postedUnverified")
    }

    static func boundedDisplayTitle(for snippet: SnippetModel) -> String? {
        guard !snippet.isSecret else { return nil }
        let rawCandidate = !snippet.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? snippet.label
            : snippet.title
        let collapsed = rawCandidate
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxAnnouncedTitleLength {
            return collapsed
        }
        let prefix = collapsed.prefix(maxAnnouncedTitleLength - 1)
        return "\(prefix)…"
    }

    static func expansionRefusedMessage(
        for reason: ExpansionRefusalReason,
        localization: LocalizationManager = .shared
    ) -> String {
        switch reason {
        case .secureInputLive:
            return localization.s("ax.announce.expansion.refused.secureInput")
        case .gateRefused:
            return localization.s("ax.announce.expansion.refused.gate")
        case .focusMoved:
            return localization.s("ax.announce.expansion.refused.focusMoved")
        case .renderFailed:
            return localization.s("ax.announce.expansion.refused.renderFailed")
        case .plannerRefused:
            return localization.s("ax.announce.expansion.refused.permissions")
        case .aiTransformRefused:
            return localization.s("ax.announce.expansion.refused.aiTransform")
        case .inlineKeyRefused:
            return localization.s("ax.announce.expansion.refused.inlineKey")
        case .userInputAfterArm:
            return localization.s("ax.announce.expansion.refused.userInput")
        case .fillInAborted:
            return localization.s("ax.announce.expansion.refused.fillInAborted")
        case .conflictPickerCancelled:
            return localization.s("ax.announce.expansion.refused.conflictPickerCancelled")
        case .pipelineRefused:
            return localization.s("ax.announce.expansion.refused.pipelineRefused")
        case .pipelineFailedSilent:
            return localization.s("ax.announce.expansion.refused.pipelineFailedSilent")
        }
    }

    static func undoCompletedMessage(
        succeeded: Bool,
        localization: LocalizationManager = .shared
    ) -> String {
        localization.s(
            succeeded
                ? "ax.announce.expansion.undoSucceeded"
                : "ax.announce.expansion.undoFailed"
        )
    }

    static func secureInputChangedMessage(
        active: Bool,
        localization: LocalizationManager = .shared
    ) -> String {
        localization.s(
            active
                ? "ax.announce.expansion.secureInputPaused"
                : "ax.announce.expansion.secureInputResumed"
        )
    }

    static func mutedContextChangedMessage(
        isMuted: Bool,
        localization: LocalizationManager = .shared
    ) -> String {
        localization.s(
            isMuted
                ? "ax.announce.expansion.mutedAppPaused"
                : "ax.announce.expansion.mutedAppResumed"
        )
    }

    // MARK: - Lifecycle announcement entry points

    func announceExpansionSucceeded(_ snippet: SnippetModel) {
        runOnMain {
            guard self.verbosityProvider() == .all else { return }
            let message = Self.expansionSucceededMessage(for: snippet, localization: self.localization)
            self.coordinator.announceImmediate(message, priority: .medium, deduplicate: false)
        }
    }

    func announceExpansionPostedUnverified(_ snippet: SnippetModel) {
        runOnMain {
            guard self.verbosityProvider() == .all else { return }
            let message = Self.expansionPostedUnverifiedMessage(for: snippet, localization: self.localization)
            self.coordinator.announceImmediate(message, priority: .medium, deduplicate: false)
        }
    }

    func announceExpansionRefused(_ reason: ExpansionRefusalReason) {
        runOnMain {
            let verbosity = self.verbosityProvider()
            guard verbosity == .all || verbosity == .errorsAndUndoOnly else { return }
            let currentTime = self.now()
            if let lastReason = self.lastRefusalReason,
               let lastAt = self.lastRefusalAt,
               lastReason == reason,
               currentTime.timeIntervalSince(lastAt) < self.refusalCooldown {
                return
            }
            self.lastRefusalReason = reason
            self.lastRefusalAt = currentTime
            let message = Self.expansionRefusedMessage(for: reason, localization: self.localization)
            self.coordinator.announceImmediate(message, priority: .high, deduplicate: false)
        }
    }

    func announceUndoCompleted(succeeded: Bool) {
        runOnMain {
            let verbosity = self.verbosityProvider()
            guard verbosity == .all || verbosity == .errorsAndUndoOnly else { return }
            let message = Self.undoCompletedMessage(succeeded: succeeded, localization: self.localization)
            self.coordinator.announceImmediate(
                message,
                priority: succeeded ? .medium : .high,
                deduplicate: false
            )
        }
    }

    func announceSecureInputChanged(active: Bool) {
        runOnMain {
            guard self.verbosityProvider() == .all else { return }
            let message = Self.secureInputChangedMessage(active: active, localization: self.localization)
            self.coordinator.announceCoalesced(message, priority: .medium, deduplicate: true)
        }
    }

    func announceMutedContextChanged(isMuted: Bool) {
        runOnMain {
            guard self.verbosityProvider() == .all else { return }
            let message = Self.mutedContextChangedMessage(isMuted: isMuted, localization: self.localization)
            self.coordinator.announceCoalesced(message, priority: .medium, deduplicate: true)
        }
    }

    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
