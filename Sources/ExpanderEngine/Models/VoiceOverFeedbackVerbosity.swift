import Foundation

/// Controls which expansion lifecycle events are spoken to VoiceOver users.
///
/// Declared here rather than beside the announcer because the choice travels in
/// `preferences.json`, and `SyncedPreferencesStore` must be able to reject an unknown value.
public enum VoiceOverFeedbackVerbosity: String, CaseIterable, Equatable, Sendable {
    public static let defaultsKey = "DevTypeVoiceOverFeedbackVerbosity"

    /// Announce routine expansions, refusals, undo outcomes, Secure Input, and muted-app changes.
    case all
    /// Suppress routine confirmations and background status changes; announce refusals and undos.
    case errorsAndUndoOnly
    /// Disable expansion lifecycle VoiceOver announcements.
    case off
}
