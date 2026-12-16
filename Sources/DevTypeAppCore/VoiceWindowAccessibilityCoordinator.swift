import AppKit
import ExpanderEngine

/// Shared VoiceOver announcement and accessibility descriptor coordinator for DevType's voice
/// management windows (`TranscriptionStudioWindowController`, `DictationHistoryWindowController`,
/// and future dictation sheets).
///
/// Strictly `@MainActor`-isolated and free of AppKit layout coupling so transition diffing,
/// coalesced search announcements, and descriptor formatting can be verified directly in unit
/// tests without creating windows. All spoken announcements route through
/// `VoiceOverAnnouncementCoordinator` → `DevTypeAccessibility.announce`, preserving voice capture
/// and speech playback suppression rules.
@MainActor
final class VoiceWindowAccessibilityCoordinator {

    /// Typed re-transcription lifecycle events spoken for VoiceOver users.
    enum RetranscriptionStatus: Equatable {
        case started
        case completed(providerName: String)
        case failed
        case consentRequired
    }

    private enum BatchStatusBucket: Equatable {
        case nonTerminal
        case completed
        case failed
        case cancelled

        init(status: BatchTranscriptionStatus) {
            switch status {
            case .queued, .extracting, .transcribing:
                self = .nonTerminal
            case .completed:
                self = .completed
            case .failed:
                self = .failed
            case .cancelled:
                self = .cancelled
            }
        }
    }

    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private let localization: LocalizationManager
    private var trackedBatchStatuses: [UUID: BatchStatusBucket] = [:]

    init(
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        localization: LocalizationManager = .shared
    ) {
        self.announcementCoordinator = announcementCoordinator
        self.localization = localization
    }

    // MARK: - Search Announcements

    /// Announces coalesced search result counts for filtered voice lists (e.g. Dictation History).
    func announceSearchResults(count: Int) {
        let message = VoiceOverAnnouncementCoordinator.resultsCountMessage(
            count,
            localization: localization
        )
        announcementCoordinator.announceCoalesced(
            message,
            priority: .medium
        )
    }

    // MARK: - Batch Transcription Status Diffing

    /// Records the current queue snapshot without emitting announcements (used when binding an
    /// already-populated queue so prior terminal items do not re-announce on window open).
    func seedBatchStatuses(from items: [BatchTranscriptionItem]) {
        trackedBatchStatuses = Dictionary(
            uniqueKeysWithValues: items.map { ($0.id, BatchStatusBucket(status: $0.status)) }
        )
    }

    /// Diffs `items` against previously observed statuses and emits one immediate announcement per
    /// terminal transition (`.completed`, `.failed`, `.cancelled`) while suppressing intermediate
    /// `.queued`, `.extracting`, and `.transcribing(progress:)` updates.
    func announceBatchStatusTransitions(for items: [BatchTranscriptionItem]) {
        var nextTracked: [UUID: BatchStatusBucket] = [:]
        nextTracked.reserveCapacity(items.count)

        for item in items {
            let newBucket = BatchStatusBucket(status: item.status)
            let previousBucket = trackedBatchStatuses[item.id]
            nextTracked[item.id] = newBucket

            guard newBucket != .nonTerminal, previousBucket != newBucket else {
                continue
            }

            switch newBucket {
            case .completed:
                announcementCoordinator.announceImmediate(
                    localization.s("voice.studio.announced.completed", item.fileName),
                    priority: .medium,
                    deduplicate: false
                )
            case .failed:
                announcementCoordinator.announceImmediate(
                    localization.s("voice.studio.announced.failed", item.fileName),
                    priority: .high,
                    deduplicate: false
                )
            case .cancelled:
                announcementCoordinator.announceImmediate(
                    localization.s("voice.studio.announced.cancelled", item.fileName),
                    priority: .medium,
                    deduplicate: false
                )
            case .nonTerminal:
                break
            }
        }

        trackedBatchStatuses = nextTracked
    }

    // MARK: - Re-transcription Announcements

    /// Announces a re-transcription lifecycle transition with priority mapping (`.high` for
    /// failures and missing cloud consent, `.medium` for start and completion).
    func announceRetranscription(_ status: RetranscriptionStatus) {
        switch status {
        case .started:
            announcementCoordinator.announceImmediate(
                localization.s("voice.history.retranscribe.running"),
                priority: .medium,
                deduplicate: false
            )
        case .completed(let providerName):
            announcementCoordinator.announceImmediate(
                localization.s("voice.history.retranscribe.done", providerName),
                priority: .medium,
                deduplicate: false
            )
        case .failed:
            announcementCoordinator.announceImmediate(
                localization.s("voice.history.retranscribe.failed"),
                priority: .high,
                deduplicate: false
            )
        case .consentRequired:
            announcementCoordinator.announceImmediate(
                localization.s("voice.history.retranscribe.consentRequired"),
                priority: .high,
                deduplicate: false
            )
        }
    }

    /// Cancels any pending coalesced announcements and optionally clears deduplication/batch state.
    func reset(clearHistory: Bool = false) {
        announcementCoordinator.reset(clearHistory: clearHistory)
        if clearHistory {
            trackedBatchStatuses.removeAll()
        }
    }

    // MARK: - Shared Row & Control Descriptor Builders

    /// File-scoped accessibility label for a queue item's Cancel or Retry button.
    static func queueActionLabel(
        forFileName fileName: String,
        isRetry: Bool,
        localization: LocalizationManager = .shared
    ) -> String {
        let key = isRetry ? "voice.studio.retryItem.ax" : "voice.studio.cancelItem.ax"
        return localization.s(key, fileName)
    }

    /// File-scoped accessibility label for a queue item's determinate progress bar.
    static func queueProgressLabel(
        forFileName fileName: String,
        localization: LocalizationManager = .shared
    ) -> String {
        localization.s("voice.studio.progress.ax", fileName)
    }

    /// Builds a consistent `RowAccessibilityDescriptor` for a batch transcription queue row.
    static func queueItemRowDescriptor(
        for item: BatchTranscriptionItem,
        interactiveChildren: [NSView] = [],
        localization: LocalizationManager = .shared
    ) -> RowAccessibilityDescriptor {
        var parts: [String] = [item.fileName]
        if let duration = item.durationSeconds, duration > 0 {
            parts.append(TranscriptExporter.formatClockTimestamp(duration))
        }
        parts.append(queueStatusText(for: item.status, localization: localization))
        return RowAccessibilityDescriptor(
            role: .row,
            label: parts.joined(separator: ", "),
            interactiveChildren: interactiveChildren
        )
    }

    /// Accessibility label for an editable transcript segment field carrying its 1-based index and
    /// formatted start timestamp.
    static func transcriptSegmentFieldLabel(
        index: Int,
        startSeconds: Double,
        localization: LocalizationManager = .shared
    ) -> String {
        let timestamp = TranscriptExporter.formatClockTimestamp(startSeconds)
        return localization.s("voice.studio.segment.ax", index + 1, timestamp)
    }

    /// Builds a `RowAccessibilityDescriptor` for a transcript segment row, keeping `bodyField`
    /// exposed as an interactive editable text field.
    static func transcriptSegmentRowDescriptor(
        index: Int,
        segment: SpeechSegment,
        bodyField: NSTextField,
        localization: LocalizationManager = .shared
    ) -> RowAccessibilityDescriptor {
        let fieldLabel = transcriptSegmentFieldLabel(
            index: index,
            startSeconds: segment.startSeconds,
            localization: localization
        )
        return RowAccessibilityDescriptor(
            role: .row,
            label: fieldLabel,
            interactiveChildren: [bodyField]
        )
    }

    /// Builds a single-unit `RowAccessibilityDescriptor` for a dictation history session row,
    /// collapsing decorative subviews (including the waveform indicator) into one utterance.
    static func dictationHistoryRowDescriptor(
        timestamp: String,
        preview: String,
        hasAudio: Bool,
        statusText: String,
        localization: LocalizationManager = .shared
    ) -> RowAccessibilityDescriptor {
        var parts: [String] = []
        if !timestamp.isEmpty {
            parts.append(timestamp)
        }
        if !statusText.isEmpty {
            parts.append(statusText)
        }
        if hasAudio {
            parts.append(localization.s("voice.history.row.hasAudio.ax"))
        }
        if !preview.isEmpty {
            parts.append(preview)
        }
        return RowAccessibilityDescriptor(
            role: .row,
            label: parts.joined(separator: ", ")
        )
    }

    private static func queueStatusText(
        for status: BatchTranscriptionStatus,
        localization: LocalizationManager
    ) -> String {
        switch status {
        case .queued:
            return localization.s("voice.studio.status.queued")
        case .extracting:
            return localization.s("voice.studio.status.extracting")
        case .transcribing(let progress):
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            return "\(pct)%"
        case .completed:
            return localization.s("voice.studio.status.done")
        case .failed:
            return localization.s("voice.studio.status.failed")
        case .cancelled:
            return localization.s("voice.studio.status.cancelled")
        }
    }
}
