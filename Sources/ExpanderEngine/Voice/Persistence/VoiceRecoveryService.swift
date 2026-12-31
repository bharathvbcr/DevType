import Foundation

public struct RecoverableVoiceSession: Sendable, Identifiable {
    public var id: VoiceSessionID { snapshot.sessionID }
    public let snapshot: VoiceSessionSnapshot
    public let directoryURL: URL
    public let audioFileURL: URL?
    public let audioArtifact: AudioArtifact?
    public let rawTranscript: RawTranscript?
    public let finalTranscript: FinalTranscript?
    public let receipt: DeliveryReceipt?
    public let isDelivered: Bool
    /// The user cancelled this dictation themselves, so its audio is not something to rescue.
    public let isDiscardedByUser: Bool

    public init(
        snapshot: VoiceSessionSnapshot,
        directoryURL: URL,
        audioFileURL: URL?,
        audioArtifact: AudioArtifact? = nil,
        rawTranscript: RawTranscript?,
        finalTranscript: FinalTranscript?,
        receipt: DeliveryReceipt?,
        isDelivered: Bool,
        isDiscardedByUser: Bool = false
    ) {
        self.snapshot = snapshot
        self.directoryURL = directoryURL
        self.audioFileURL = audioFileURL
        self.audioArtifact = audioArtifact
        self.rawTranscript = rawTranscript
        self.finalTranscript = finalTranscript
        self.receipt = receipt
        self.isDelivered = isDelivered
        self.isDiscardedByUser = isDiscardedByUser
    }
}

public final class VoiceRecoveryService: Sendable {
    public static let shared = VoiceRecoveryService()

    /// Launch recovery keeps only this many candidate directories in memory and opens artifacts
    /// for only those candidates. The scan ceiling scales with `VoicePreferences.historyMaxSessions`
    /// (minimum 50, capped at 500) so normal stores are inspected completely while a corrupt
    /// directory flood cannot fan out reads.
    internal struct ScanLimits: Sendable {
        static let minimumCandidateDirectories = 50
        static let maximumAllowedCandidateDirectories = 500

        static var standard: ScanLimits {
            ScanLimits(
                maximumCandidateDirectories: min(
                    maximumAllowedCandidateDirectories,
                    max(minimumCandidateDirectories, VoicePreferences.historyMaxSessions)
                ),
                maximumManifestBytes: 1 * 1_024 * 1_024,
                maximumRawTranscriptBytes: 1 * 1_024 * 1_024,
                maximumFinalTranscriptBytes: 4 * 1_024 * 1_024,
                maximumDeliveryReceiptBytes: 64 * 1_024
            )
        }

        var maximumCandidateDirectories: Int
        var maximumManifestBytes: Int
        var maximumRawTranscriptBytes: Int
        var maximumFinalTranscriptBytes: Int
        var maximumDeliveryReceiptBytes: Int

        init(
            maximumCandidateDirectories: Int,
            maximumManifestBytes: Int,
            maximumRawTranscriptBytes: Int,
            maximumFinalTranscriptBytes: Int,
            maximumDeliveryReceiptBytes: Int
        ) {
            self.maximumCandidateDirectories = max(0, maximumCandidateDirectories)
            self.maximumManifestBytes = max(0, maximumManifestBytes)
            self.maximumRawTranscriptBytes = max(0, maximumRawTranscriptBytes)
            self.maximumFinalTranscriptBytes = max(0, maximumFinalTranscriptBytes)
            self.maximumDeliveryReceiptBytes = max(0, maximumDeliveryReceiptBytes)
        }
    }

    /// Content-free accounting for one bounded scan. `candidateDirectoriesSkippedByLimit` is exact
    /// when `directoryEnumerationWasComplete` is true; callers must not present a partial count as
    /// complete after an enumerator or metadata failure.
    public struct ScanReport: Sendable {
        public let sessions: [RecoverableVoiceSession]
        public let candidateDirectoriesObserved: Int
        public let candidateDirectoriesInspected: Int
        public let candidateDirectoriesSkippedByLimit: Int
        public let candidateDirectoriesRejected: Int
        public let corruptArtifactCount: Int
        public let oversizedArtifactCount: Int
        public let directoryEnumerationWasComplete: Bool

        /// Safe for OSLog and copied diagnostics: counts and a completeness bit, never paths,
        /// provider payloads, or recovered transcript text.
        public var diagnosticSummary: String {
            "observed=\(candidateDirectoriesObserved) "
                + "inspected=\(candidateDirectoriesInspected) "
                + "skippedByLimit=\(candidateDirectoriesSkippedByLimit) "
                + "rejected=\(candidateDirectoriesRejected) "
                + "corruptArtifacts=\(corruptArtifactCount) "
                + "oversizedArtifacts=\(oversizedArtifactCount) "
                + "enumerationComplete=\(directoryEnumerationWasComplete)"
        }
    }

    private let sessionStore: VoiceSessionStore
    private let customScanLimits: ScanLimits?
    private let liveSessions: VoiceLiveSessionRegistry

    private var effectiveScanLimits: ScanLimits {
        customScanLimits ?? .standard
    }

    public convenience init(
        sessionStore: VoiceSessionStore = VoiceSessionStore.shared,
        liveSessions: VoiceLiveSessionRegistry = .shared
    ) {
        self.init(sessionStore: sessionStore, customScanLimits: nil, liveSessions: liveSessions)
    }

    internal init(
        sessionStore: VoiceSessionStore = VoiceSessionStore.shared,
        scanLimits: ScanLimits,
        liveSessions: VoiceLiveSessionRegistry = .shared
    ) {
        self.init(sessionStore: sessionStore, customScanLimits: scanLimits, liveSessions: liveSessions)
    }

    private init(
        sessionStore: VoiceSessionStore,
        customScanLimits: ScanLimits?,
        liveSessions: VoiceLiveSessionRegistry
    ) {
        self.sessionStore = sessionStore
        self.customScanLimits = customScanLimits
        self.liveSessions = liveSessions
    }

    public func scanRecoverableSessions(baseDirectory: URL? = nil) -> [RecoverableVoiceSession] {
        scanReport(baseDirectory: baseDirectory).sessions
    }

    public func scanReport(baseDirectory: URL? = nil) -> ScanReport {
        let baseDir = baseDirectory ?? SupportDirectory.voiceSessions
        let enumeration = boundedCandidateDirectories(at: baseDir)
        var results: [RecoverableVoiceSession] = []
        results.reserveCapacity(enumeration.candidates.count)
        var issues = ArtifactIssueCounts()

        for candidate in enumeration.candidates {
            if let session = readSession(at: candidate.url, issues: &issues) {
                results.append(session)
            }
        }

        let sessions = results.sorted { lhs, rhs in
            if lhs.snapshot.createdAt != rhs.snapshot.createdAt {
                return lhs.snapshot.createdAt > rhs.snapshot.createdAt
            }
            return lhs.directoryURL.standardizedFileURL.path
                < rhs.directoryURL.standardizedFileURL.path
        }
        let report = ScanReport(
            sessions: sessions,
            candidateDirectoriesObserved: enumeration.observedCount,
            candidateDirectoriesInspected: enumeration.candidates.count,
            candidateDirectoriesSkippedByLimit: max(
                0,
                enumeration.observedCount - enumeration.candidates.count
            ),
            candidateDirectoriesRejected: issues.candidateDirectoriesRejected,
            corruptArtifactCount: issues.corruptArtifactCount,
            oversizedArtifactCount: issues.oversizedArtifactCount,
            directoryEnumerationWasComplete: enumeration.wasComplete
        )
        if report.candidateDirectoriesSkippedByLimit > 0
            || report.candidateDirectoriesRejected > 0
            || report.corruptArtifactCount > 0
            || report.oversizedArtifactCount > 0
            || !report.directoryEnumerationWasComplete {
            DevTypeLog.voice.notice(
                "[Voice] bounded recovery scan: \(report.diagnosticSummary, privacy: .public)"
            )
        }
        return report
    }

    /// Sessions that produced text or saved recoverable audio (> `emptyCaptureByteCount`) but were
    /// never delivered — the app was killed, recognition failed, or the target app went away
    /// mid-insert. Excludes user-discarded and live in-flight sessions.
    public func recoverableUndelivered(baseDirectory: URL? = nil) -> [RecoverableVoiceSession] {
        scanRecoverableSessions(baseDirectory: baseDirectory).filter { session in
            guard !session.isDelivered,
                  !session.isDiscardedByUser,
                  !liveSessions.isLive(session.id) else {
                return false
            }
            return !Self.recoveredText(session).isEmpty || Self.hasRecoverableAudio(session)
        }
    }

    /// Delivered and undelivered dictation sessions for the Dictation History browser,
    /// ordered newest first and optionally filtered by a case-insensitive search query.
    public func recentHistory(
        query: String? = nil,
        limit: Int? = nil,
        baseDirectory: URL? = nil
    ) -> [RecoverableVoiceSession] {
        let cap = max(0, limit ?? VoicePreferences.historyMaxSessions)
        guard cap > 0 else { return [] }

        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sessions = scanRecoverableSessions(baseDirectory: baseDirectory).filter { session in
            // The in-flight session (manifest plus a capture.caf still being written) is not
            // history yet: it must not be played, deleted or re-transcribed from the browser.
            guard !liveSessions.isLive(session.id) else { return false }
            let hasTranscript = !Self.recoveredText(session).isEmpty
            let hasAudio = session.audioFileURL != nil
            guard hasTranscript || hasAudio else { return false }
            guard !trimmedQuery.isEmpty else { return true }
            return Self.matchesSearchQuery(trimmedQuery, session: session)
        }
        return Array(sessions.prefix(cap))
    }

    /// Loads a single persisted session by ID so the history browser can refresh after
    /// re-transcription or audio-only deletion without rescanning the entire store.
    public func session(
        id: VoiceSessionID,
        baseDirectory: URL? = nil
    ) -> RecoverableVoiceSession? {
        let baseDir = baseDirectory ?? SupportDirectory.voiceSessions
        let directURL = baseDir.appendingPathComponent(id.description, isDirectory: true)
        var issues = ArtifactIssueCounts()
        if let direct = readSession(at: directURL, issues: &issues), direct.id == id {
            return direct
        }
        return scanRecoverableSessions(baseDirectory: baseDirectory)
            .first(where: { $0.id == id })
    }

    private static func matchesSearchQuery(
        _ query: String,
        session: RecoverableVoiceSession
    ) -> Bool {
        if recoveredText(session).localizedCaseInsensitiveContains(query) {
            return true
        }
        if let raw = session.rawTranscript?.text,
           raw.localizedCaseInsensitiveContains(query) {
            return true
        }
        if session.snapshot.effectiveSpeechProvider.displayName
            .localizedCaseInsensitiveContains(query) {
            return true
        }
        if session.snapshot.toneCategory.rawValue.localizedCaseInsensitiveContains(query) {
            return true
        }
        if let bundleID = session.snapshot.targetLease.bundleIdentifier,
           bundleID.localizedCaseInsensitiveContains(query) {
            return true
        }
        return false
    }

    /// Bounded recent dictation history in newest-first order, including both delivered and
    /// undelivered sessions that produced non-empty transcript text.
    public func recentHistorySessions(
        limit: Int = 15,
        baseDirectory: URL? = nil
    ) -> [RecoverableVoiceSession] {
        guard limit > 0 else { return [] }
        // One query owns history (recentHistory); the menu shows only sessions with text.
        let nonEmpty = recentHistory(limit: Int.max, baseDirectory: baseDirectory).lazy.filter { session in
            !Self.recoveredText(session).isEmpty
        }
        return Array(nonEmpty.prefix(limit))
    }

    /// Deletes all retained delivered session directories via `discard(_:)`, leaving undelivered
    /// recovery sessions intact. Returns the number of directories removed.
    @discardableResult
    public func discardDeliveredSessions(baseDirectory: URL? = nil) -> Int {
        let delivered = scanRecoverableSessions(baseDirectory: baseDirectory).filter(\.isDelivered)
        var removed = 0
        for session in delivered where discard(session) {
            removed += 1
        }
        return removed
    }

    /// The best text a recovered session can offer.
    public static func recoveredText(_ session: RecoverableVoiceSession) -> String {
        let final = session.finalTranscript?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !final.isEmpty { return final }
        return session.rawTranscript?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// The CAF writer reserves this much for the file header; a recording with any sound is larger.
    static let emptyCaptureByteCount: Int64 = 4_096

    /// True when the session has a persisted `capture.caf` larger than the empty CAF header size.
    public static func hasRecoverableAudio(_ session: RecoverableVoiceSession) -> Bool {
        guard let audioURL = session.audioFileURL else { return false }
        return audioByteCount(at: audioURL) > emptyCaptureByteCount
    }

    private static func audioByteCount(at audioURL: URL) -> Int64 {
        guard let values = try? audioURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return 0
        }
        return Int64(max(0, size))
    }

    /// True when the recording is the only copy of what the user said: it holds sound, produced no
    /// readable text, never reached an app, and was not cancelled by the user.
    private static func audioIsOnlyCopy(_ session: RecoverableVoiceSession, audioBytes: Int64) -> Bool {
        !session.isDelivered
            && !session.isDiscardedByUser
            && audioBytes > emptyCaptureByteCount
            && recoveredText(session).isEmpty
    }

    /// Summary of a retention pruning pass. Content-free: counts and byte totals only.
    public struct PruneReport: Sendable, Equatable {
        public let removedSessions: Int
        public let removedAudioFiles: Int
        public let freedBytes: Int64

        public init(removedSessions: Int, removedAudioFiles: Int, freedBytes: Int64) {
            self.removedSessions = removedSessions
            self.removedAudioFiles = removedAudioFiles
            self.freedBytes = freedBytes
        }
    }

    /// Runs retention pruning using the user's persisted `VoicePreferences` settings for
    /// transcript retention, independent audio retention, session cap, and disk-size cap.
    @discardableResult
    public func pruneWithPreferences(
        baseDirectory: URL? = nil,
        now: Date = Date()
    ) -> PruneReport {
        pruneReport(
            olderThan: VoicePreferences.transcriptRetentionSeconds,
            audioOlderThan: VoicePreferences.audioRetentionSeconds,
            keepingAtMost: VoicePreferences.historyMaxSessions,
            maxDiskBytes: VoicePreferences.historyMaxDiskBytes,
            baseDirectory: baseDirectory,
            now: now
        )
    }

    /// Deletes session directories that are no longer useful.
    ///
    /// Every dictation writes a directory containing the captured audio, so without this
    /// the store grows without bound — a long-running install would accumulate gigabytes of
    /// recordings that nothing will ever read again.
    ///
    /// Delivered sessions past `olderThan` go first. Undelivered ones are kept longer
    /// because they are the only copy of something the user said and never received, but
    /// they are still bounded: past `keepingAtMost` the oldest are dropped.
    ///
    /// When `audioOlderThan` is provided, expired `capture.caf` files are deleted while
    /// preserving lightweight JSON transcripts until `olderThan` expires. Audio that is the only
    /// copy of a dictation (`audioIsOnlyCopy`) does not expire and ranks with undelivered text
    /// under `keepingAtMost`. When `maxDiskBytes` is provided, oldest replaceable audio is evicted
    /// first; only-copy audio goes next only if the cap cannot be met without it, then delivered
    /// sessions.
    @discardableResult
    public func prune(
        olderThan maxAge: TimeInterval = 7 * 24 * 60 * 60,
        audioOlderThan audioMaxAge: TimeInterval? = nil,
        keepingAtMost limit: Int = 50,
        maxDiskBytes: Int64? = nil,
        baseDirectory: URL? = nil,
        now: Date = Date()
    ) -> Int {
        pruneReport(
            olderThan: maxAge,
            audioOlderThan: audioMaxAge,
            keepingAtMost: limit,
            maxDiskBytes: maxDiskBytes,
            baseDirectory: baseDirectory,
            now: now
        ).removedSessions
    }

    @discardableResult
    public func pruneReport(
        olderThan maxAge: TimeInterval = VoicePreferences.transcriptRetentionSeconds,
        audioOlderThan audioMaxAge: TimeInterval? = VoicePreferences.audioRetentionSeconds,
        keepingAtMost limit: Int = VoicePreferences.historyMaxSessions,
        maxDiskBytes: Int64? = VoicePreferences.historyMaxDiskBytes,
        baseDirectory: URL? = nil,
        now: Date = Date()
    ) -> PruneReport {
        let baseDir = baseDirectory ?? SupportDirectory.voiceSessions
        let boundedLimit = max(0, limit)
        var retained: [RetentionCandidate] = []
        retained.reserveCapacity(min(boundedLimit, ScanLimits.standard.maximumCandidateDirectories))
        var removedSessions = 0
        var removedAudioFiles = 0
        var freedBytes: Int64 = 0
        var issues = ArtifactIssueCounts()

        // Unlike launch recovery, retention must visit the complete directory stream: reusing the
        // 50-item recovery projection would permanently strand every older directory. The top-K
        // set contains metadata only; decoded transcript objects are released after each visit.
        let enumeration = enumerateCandidateDirectories(at: baseDir) { candidate in
            guard let session = readSession(at: candidate.url, issues: &issues) else { return }
            // Never prune the session the coordinator is still writing (its capture.caf is open).
            guard !liveSessions.isLive(session.id) else { return }
            let age = now.timeIntervalSince(session.snapshot.createdAt)
            let expired = session.isDelivered && age > maxAge
            let sizes = directoryByteUsage(at: session.directoryURL, audioFileURL: session.audioFileURL)
            if expired {
                if discard(session) {
                    removedSessions += 1
                    freedBytes += sizes.totalBytes
                }
                return
            }

            var currentAudioURL = session.audioFileURL
            var currentAudioBytes = sizes.audioBytes
            var currentTotalBytes = sizes.totalBytes

            let audioIsOnlyCopy = Self.audioIsOnlyCopy(session, audioBytes: currentAudioBytes)
            if let audioMaxAge,
               age > audioMaxAge,
               !audioIsOnlyCopy,
               let audioURL = currentAudioURL,
               discardAudioFile(at: audioURL) {
                removedAudioFiles += 1
                freedBytes += currentAudioBytes
                currentTotalBytes = max(0, currentTotalBytes - currentAudioBytes)
                currentAudioBytes = 0
                currentAudioURL = nil
            }

            let retentionCandidate = RetentionCandidate(
                directoryURL: session.directoryURL,
                audioFileURL: currentAudioURL,
                createdAt: session.snapshot.createdAt,
                isRecovery: audioIsOnlyCopy
                    || (!session.isDelivered && !Self.recoveredText(session).isEmpty),
                isDelivered: session.isDelivered,
                audioIsOnlyCopy: audioIsOnlyCopy,
                audioBytes: currentAudioBytes,
                totalBytes: currentTotalBytes
            )
            if let rejected = insertRetentionCandidate(
                retentionCandidate,
                into: &retained,
                limit: boundedLimit
            ), discardDirectory(at: rejected.directoryURL) {
                removedSessions += 1
                freedBytes += rejected.totalBytes
            }
        }

        if let maxDiskBytes, maxDiskBytes >= 0 {
            var totalRetainedBytes = retained.reduce(Int64(0)) { $0 + $1.totalBytes }

            // Phase 1: Evict oldest/lowest-priority replaceable `capture.caf` files first so
            // transcripts stay readable.
            if totalRetainedBytes > maxDiskBytes {
                for index in retained.indices.reversed() {
                    guard totalRetainedBytes > maxDiskBytes else { break }
                    guard !retained[index].audioIsOnlyCopy,
                          let audioURL = retained[index].audioFileURL else { continue }
                    if discardAudioFile(at: audioURL) {
                        let audioBytes = retained[index].audioBytes
                        removedAudioFiles += 1
                        freedBytes += audioBytes
                        totalRetainedBytes = max(0, totalRetainedBytes - audioBytes)
                        retained[index].audioFileURL = nil
                        retained[index].audioBytes = 0
                        retained[index].totalBytes = max(0, retained[index].totalBytes - audioBytes)
                    }
                }
            }

            /// Evicts the oldest matching sessions while `overCap` holds.
            func evictOldest(_ isEvictable: (RetentionCandidate) -> Bool, while overCap: () -> Bool) {
                var index = retained.count - 1
                while overCap(), index >= 0 {
                    let candidate = retained[index]
                    if isEvictable(candidate), discardDirectory(at: candidate.directoryURL) {
                        removedSessions += 1
                        if candidate.audioFileURL != nil { removedAudioFiles += 1 }
                        freedBytes += candidate.totalBytes
                        totalRetainedBytes = max(0, totalRetainedBytes - candidate.totalBytes)
                        retained.remove(at: index)
                    }
                    index -= 1
                }
            }

            // Phase 2: Recordings that never became text, oldest first, but only while they are over
            // the cap by themselves. Delivered sessions are now small JSON; deleting that history
            // could not make room for the recordings, so it must not be spent trying.
            evictOldest(\.audioIsOnlyCopy) {
                retained.reduce(Int64(0)) { $0 + ($1.isDelivered ? 0 : $1.totalBytes) } > maxDiskBytes
            }
            // Phase 3: If that is not enough, the oldest delivered sessions. Undelivered text is the
            // only copy of words the user never received; the disk cap never deletes it (the
            // session-count cap still bounds it).
            evictOldest(\.isDelivered) { totalRetainedBytes > maxDiskBytes }
            if totalRetainedBytes > maxDiskBytes {
                DevTypeLog.voice.error(
                    "[Voice] history disk cap exceeded by undelivered sessions; kept \(totalRetainedBytes, privacy: .public) bytes over a \(maxDiskBytes, privacy: .public)-byte cap"
                )
            }
        }

        if removedAudioFiles > 0
            || issues.candidateDirectoriesRejected > 0
            || issues.corruptArtifactCount > 0
            || issues.oversizedArtifactCount > 0
            || !enumeration.wasComplete {
            let diagnosticSummary = "observed=\(enumeration.observedCount) "
                + "retained=\(retained.count) removedSessions=\(removedSessions) "
                + "removedAudio=\(removedAudioFiles) freedBytes=\(freedBytes) "
                + "rejected=\(issues.candidateDirectoriesRejected) "
                + "corruptArtifacts=\(issues.corruptArtifactCount) "
                + "oversizedArtifacts=\(issues.oversizedArtifactCount) "
                + "enumerationComplete=\(enumeration.wasComplete)"
            DevTypeLog.voice.notice(
                "[Voice] bounded recovery prune: \(diagnosticSummary, privacy: .public)"
            )
        }
        return PruneReport(
            removedSessions: removedSessions,
            removedAudioFiles: removedAudioFiles,
            freedBytes: freedBytes
        )
    }

    /// Removes only the `capture.caf` audio recording for one session, preserving its
    /// manifest, transcripts, and delivery receipt.
    @discardableResult
    public func discardAudio(for session: RecoverableVoiceSession) -> Bool {
        let audioURL = session.audioFileURL ?? session.directoryURL.appendingPathComponent("capture.caf")
        return discardAudioFile(at: audioURL)
    }

    /// Removes one session's directory. Returns whether anything was deleted.
    @discardableResult
    public func discard(_ session: RecoverableVoiceSession) -> Bool {
        discardDirectory(at: session.directoryURL)
    }

    private func discardAudioFile(at audioURL: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: audioURL.path) else { return false }
        do {
            try FileManager.default.removeItem(at: audioURL)
            return true
        } catch {
            DevTypeLog.app.error(
                "[Voice] could not remove session audio \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return false
        }
    }

    private func discardDirectory(at directoryURL: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: directoryURL)
            return true
        } catch {
            DevTypeLog.app.error(
                "[Voice] could not remove recovered session directory \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return false
        }
    }

    private func directoryByteUsage(
        at directoryURL: URL,
        audioFileURL: URL?
    ) -> (audioBytes: Int64, totalBytes: Int64) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }
        let standardizedAudioPath = audioFileURL?.standardizedFileURL.path
        var audioBytes: Int64 = 0
        var totalBytes: Int64 = 0
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            let bytes = Int64(max(0, size))
            totalBytes += bytes
            if entry.standardizedFileURL.path == standardizedAudioPath {
                audioBytes = bytes
            }
        }
        return (audioBytes, totalBytes)
    }

    private struct CandidateDirectory {
        let url: URL
        let recency: Date
    }

    private struct CandidateEnumeration {
        let candidates: [CandidateDirectory]
        let observedCount: Int
        let wasComplete: Bool
    }

    private struct DirectoryEnumeration {
        let observedCount: Int
        let wasComplete: Bool
    }

    private struct ArtifactIssueCounts {
        var candidateDirectoriesRejected = 0
        var corruptArtifactCount = 0
        var oversizedArtifactCount = 0
    }

    private struct RetentionCandidate {
        let directoryURL: URL
        var audioFileURL: URL?
        let createdAt: Date
        let isRecovery: Bool
        let isDelivered: Bool
        let audioIsOnlyCopy: Bool
        var audioBytes: Int64
        var totalBytes: Int64
    }

    private enum ArtifactRead<Value> {
        case missing
        case value(Value)
        case oversized
        case corrupt
    }

    /// Streams top-level directory metadata and retains only the newest bounded candidate set.
    /// This intentionally does not call `contentsOfDirectory`, which would first materialize every
    /// attacker- or crash-created entry before a limit could be applied.
    private func boundedCandidateDirectories(at baseDirectory: URL) -> CandidateEnumeration {
        let limits = effectiveScanLimits
        var candidates: [CandidateDirectory] = []
        candidates.reserveCapacity(limits.maximumCandidateDirectories)
        let enumeration = enumerateCandidateDirectories(at: baseDirectory) { candidate in
            insertCandidate(candidate, into: &candidates, limit: limits.maximumCandidateDirectories)
        }
        return CandidateEnumeration(
            candidates: candidates,
            observedCount: enumeration.observedCount,
            wasComplete: enumeration.wasComplete
        )
    }

    /// Visits every top-level directory without retaining the directory listing. Callers choose
    /// their own bounded projection; the returned completeness bit prevents partial enumeration
    /// from being reported as exhaustive.
    private func enumerateCandidateDirectories(
        at baseDirectory: URL,
        visit: (CandidateDirectory) -> Void
    ) -> DirectoryEnumeration {
        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .contentModificationDateKey,
            .creationDateKey,
        ]
        var wasComplete = true
        guard let enumerator = FileManager.default.enumerator(
            at: baseDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
            errorHandler: { _, _ in
                wasComplete = false
                return true
            }
        ) else {
            return DirectoryEnumeration(observedCount: 0, wasComplete: false)
        }

        var observedCount = 0

        for case let url as URL in enumerator {
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: Set(keys))
            } catch {
                wasComplete = false
                continue
            }
            guard values.isDirectory == true else { continue }

            observedCount += 1
            let candidate = CandidateDirectory(
                url: url,
                recency: values.contentModificationDate ?? values.creationDate ?? .distantPast
            )
            visit(candidate)
        }

        return DirectoryEnumeration(
            observedCount: observedCount,
            wasComplete: wasComplete
        )
    }

    private func insertCandidate(
        _ candidate: CandidateDirectory,
        into candidates: inout [CandidateDirectory],
        limit: Int
    ) {
        guard limit > 0 else { return }

        let insertionIndex = candidates.firstIndex {
            Self.candidatePrecedes(candidate, $0)
        } ?? candidates.endIndex
        if candidates.count < limit {
            candidates.insert(candidate, at: insertionIndex)
        } else if insertionIndex < candidates.endIndex {
            candidates.insert(candidate, at: insertionIndex)
            candidates.removeLast()
        }
    }

    private static func candidatePrecedes(
        _ lhs: CandidateDirectory,
        _ rhs: CandidateDirectory
    ) -> Bool {
        if lhs.recency != rhs.recency {
            return lhs.recency > rhs.recency
        }
        return lhs.url.standardizedFileURL.path < rhs.url.standardizedFileURL.path
    }

    /// Maintains the whole-store retention winners in priority order while using O(limit) memory.
    /// A returned candidate is permanently below the current top-K boundary and can be deleted:
    /// later candidates can only keep or raise that boundary, never make the rejected item win.
    private func insertRetentionCandidate(
        _ candidate: RetentionCandidate,
        into retained: inout [RetentionCandidate],
        limit: Int
    ) -> RetentionCandidate? {
        guard limit > 0 else { return candidate }

        let insertionIndex = retained.firstIndex {
            Self.retentionCandidatePrecedes(candidate, $0)
        } ?? retained.endIndex
        if retained.count < limit {
            retained.insert(candidate, at: insertionIndex)
            return nil
        }
        guard insertionIndex < retained.endIndex else { return candidate }
        retained.insert(candidate, at: insertionIndex)
        return retained.removeLast()
    }

    private static func retentionCandidatePrecedes(
        _ lhs: RetentionCandidate,
        _ rhs: RetentionCandidate
    ) -> Bool {
        if lhs.isRecovery != rhs.isRecovery {
            return lhs.isRecovery
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.directoryURL.standardizedFileURL.path
            < rhs.directoryURL.standardizedFileURL.path
    }

    private func readSession(
        at sessionDirectory: URL,
        issues: inout ArtifactIssueCounts
    ) -> RecoverableVoiceSession? {
        let scanLimits = effectiveScanLimits
        let manifestURL = sessionDirectory.appendingPathComponent("manifest.json")
        let snapshot: VoiceSessionSnapshot
        switch readArtifact(
            VoiceSessionSnapshot.self,
            at: manifestURL,
            maximumBytes: scanLimits.maximumManifestBytes
        ) {
        case .value(let decoded):
            snapshot = decoded
        case .oversized:
            issues.candidateDirectoriesRejected += 1
            issues.oversizedArtifactCount += 1
            return nil
        case .missing, .corrupt:
            issues.candidateDirectoriesRejected += 1
            issues.corruptArtifactCount += 1
            return nil
        }

        // A missing receipt means delivery never committed. An existing receipt that cannot be
        // read does not prove the opposite: its state is unknown, so fail closed instead of
        // surfacing a potentially already-delivered transcript as a recovery.
        let receiptURL = sessionDirectory.appendingPathComponent("delivery-receipt.json")
        let receipt: DeliveryReceipt?
        switch readArtifact(
            DeliveryReceipt.self,
            at: receiptURL,
            maximumBytes: scanLimits.maximumDeliveryReceiptBytes
        ) {
        case .missing:
            receipt = nil
        case .value(let decoded):
            receipt = decoded
        case .oversized:
            issues.candidateDirectoriesRejected += 1
            issues.oversizedArtifactCount += 1
            return nil
        case .corrupt:
            issues.candidateDirectoriesRejected += 1
            issues.corruptArtifactCount += 1
            return nil
        }

        let rawTranscript = optionalArtifactValue(
            readArtifact(
                RawTranscript.self,
                at: sessionDirectory.appendingPathComponent("raw-transcript.json"),
                maximumBytes: scanLimits.maximumRawTranscriptBytes
            ),
            corruptArtifactCount: &issues.corruptArtifactCount,
            oversizedArtifactCount: &issues.oversizedArtifactCount
        )
        let finalTranscript = optionalArtifactValue(
            readArtifact(
                FinalTranscript.self,
                at: sessionDirectory.appendingPathComponent("final-transcript.json"),
                maximumBytes: scanLimits.maximumFinalTranscriptBytes
            ),
            corruptArtifactCount: &issues.corruptArtifactCount,
            oversizedArtifactCount: &issues.oversizedArtifactCount
        )
        let audioArtifact = optionalArtifactValue(
            readArtifact(
                AudioArtifact.self,
                at: sessionDirectory.appendingPathComponent("audio-artifact.json"),
                maximumBytes: scanLimits.maximumManifestBytes
            ),
            corruptArtifactCount: &issues.corruptArtifactCount,
            oversizedArtifactCount: &issues.oversizedArtifactCount
        )
        let cafURL = sessionDirectory.appendingPathComponent("capture.caf")

        return RecoverableVoiceSession(
            snapshot: snapshot,
            directoryURL: sessionDirectory,
            audioFileURL: FileManager.default.fileExists(atPath: cafURL.path) ? cafURL : nil,
            audioArtifact: audioArtifact,
            rawTranscript: rawTranscript,
            finalTranscript: finalTranscript,
            receipt: receipt,
            isDelivered: receipt != nil,
            isDiscardedByUser: FileManager.default.fileExists(
                atPath: sessionDirectory.appendingPathComponent(VoiceSessionStore.discardedMarkerName).path
            )
        )
    }

    private func readArtifact<Value: Decodable>(
        _ type: Value.Type,
        at url: URL,
        maximumBytes: Int
    ) -> ArtifactRead<Value> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard maximumBytes >= 0, maximumBytes < Int.max else { return .oversized }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            return .corrupt
        }
        defer { try? handle.close() }

        do {
            let initialSize = try handle.seekToEnd()
            guard initialSize <= UInt64(maximumBytes) else { return .oversized }
            try handle.seek(toOffset: 0)

            var data = Data()
            data.reserveCapacity(min(maximumBytes + 1, 64 * 1_024))
            while data.count <= maximumBytes {
                let remaining = maximumBytes + 1 - data.count
                guard let chunk = try handle.read(upToCount: min(remaining, 64 * 1_024)),
                      !chunk.isEmpty else {
                    break
                }
                data.append(chunk)
            }
            guard data.count <= maximumBytes else { return .oversized }
            return .value(try JSONDecoder().decode(type, from: data))
        } catch {
            return .corrupt
        }
    }

    private func optionalArtifactValue<Value>(
        _ artifact: ArtifactRead<Value>,
        corruptArtifactCount: inout Int,
        oversizedArtifactCount: inout Int
    ) -> Value? {
        switch artifact {
        case .missing:
            return nil
        case .value(let value):
            return value
        case .oversized:
            oversizedArtifactCount += 1
            return nil
        case .corrupt:
            corruptArtifactCount += 1
            return nil
        }
    }
}
