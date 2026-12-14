import Foundation
import os

/// Runs `SnippetTagSuggester` over a whole library.
///
/// The suggester was built for one snippet in the editor, where the model has a body the user
/// just typed. An import is the opposite case and the more valuable one: a library arrives all
/// at once, and unless the source file carried `search_terms` every snippet in it is untagged —
/// which now means unfindable by tag and invisible to the Tagged filter.
///
/// Everything the model returns still goes through `normalizedTags`; this type adds no new
/// trust in it. What it adds is the batch discipline: eligibility, a hard cap, cancellation,
/// and a summary that says what it skipped rather than reporting partial work as complete.
public enum SnippetLibraryTagger {

    /// The model call costs real time — roughly a second each on warm assets. Past this many
    /// snippets the run stops and says so; a 2,000-entry import must not silently become a
    /// half-hour of model time.
    public static let maximumBatchSize = 200

    public struct Summary: Equatable, Sendable, Codable {
        /// Snippets that came back with at least one usable tag.
        public var tagged: Int = 0
        /// Eligible, asked about, nothing usable returned (including timed-out items).
        public var noSuggestion: Int = 0
        /// Not eligible: already tagged, a secret, or too short to carry a topic.
        public var skipped: Int = 0
        /// Eligible but beyond `maximumBatchSize`, left when the run was cancelled, or refused
        /// because the model was still busy with an earlier item that outlived its timeout.
        /// Non-zero means this run did **not** cover the library.
        public var notAttempted: Int = 0
        /// Eligible snippets whose tag suggestion hit `SnippetTagSuggester.timeoutSeconds`.
        public var timedOut: Int = 0
        /// Total monotonic elapsed milliseconds across the batch run.
        public var elapsedMs: Double = 0

        public var isComplete: Bool { notAttempted == 0 }

        public init(
            tagged: Int = 0,
            noSuggestion: Int = 0,
            skipped: Int = 0,
            notAttempted: Int = 0,
            timedOut: Int = 0,
            elapsedMs: Double = 0
        ) {
            self.tagged = tagged
            self.noSuggestion = noSuggestion
            self.skipped = skipped
            self.notAttempted = notAttempted
            self.timedOut = timedOut
            self.elapsedMs = elapsedMs
        }

        private enum CodingKeys: String, CodingKey {
            case tagged
            case noSuggestion
            case skipped
            case notAttempted
            case timedOut
            case elapsedMs
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tagged = try container.decode(Int.self, forKey: .tagged)
            noSuggestion = try container.decode(Int.self, forKey: .noSuggestion)
            skipped = try container.decode(Int.self, forKey: .skipped)
            notAttempted = try container.decode(Int.self, forKey: .notAttempted)
            timedOut = try container.decodeIfPresent(Int.self, forKey: .timedOut) ?? 0
            elapsedMs = try container.decodeIfPresent(Double.self, forKey: .elapsedMs) ?? 0
        }
    }

    /// Whether a snippet is worth spending a model call on.
    ///
    /// Already-tagged snippets are left alone rather than topped up: an Espanso import can carry
    /// `search_terms` the author chose deliberately, and appending to those would bury them.
    public static func isEligible(_ snippet: SnippetModel) -> Bool {
        snippet.tags.isEmpty
            && SnippetTagSuggester.shouldSuggest(body: snippet.replacementText, isSecret: snippet.isSecret)
    }

    /// Tags every eligible snippet in `groups`, returning the updated library and a summary.
    ///
    /// Sequential on purpose: `SnippetTagSuggester` holds a single-flight latch, so concurrent
    /// calls would be dropped rather than parallelised — a fan-out here would report most of the
    /// library as "no suggestion" while doing almost no work.
    ///
    /// Honours cancellation between snippets. A cancelled run returns what it finished, with the
    /// remainder counted in `notAttempted`.
    public static func tagLibrary(
        _ groups: [SnippetGroup],
        engine: SnippetTagSuggester.TaggingEngine?,
        timeout: Double = SnippetTagSuggester.timeoutSeconds,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async -> (groups: [SnippetGroup], summary: Summary) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        var summary = Summary()
        var updated = groups

        let groupNames = groups.map(\.name)
        var targets: [(group: Int, snippet: Int)] = []
        for (gi, group) in groups.enumerated() {
            for (si, snippet) in group.snippets.enumerated() {
                if isEligible(snippet) {
                    targets.append((gi, si))
                } else {
                    summary.skipped += 1
                }
            }
        }

        if targets.count > maximumBatchSize {
            summary.notAttempted += targets.count - maximumBatchSize
            DevTypeLog.store.notice(
                "[AI] library tagging capped at \(maximumBatchSize, privacy: .public); \(summary.notAttempted, privacy: .public) eligible snippets not attempted"
            )
            targets = Array(targets.prefix(maximumBatchSize))
        }

        let total = targets.count
        for (index, target) in targets.enumerated() {
            if Task.isCancelled {
                summary.notAttempted += total - index
                DevTypeLog.store.notice(
                    "[AI] library tagging cancelled after \(index, privacy: .public) of \(total, privacy: .public)"
                )
                break
            }
            progress?(index, total)

            let snippet = updated[target.group].snippets[target.snippet]
            let result = await SnippetTagSuggester.suggestWithTelemetry(
                title: snippet.title,
                body: snippet.replacementText,
                isSecret: snippet.isSecret,
                existingTags: snippet.tags,
                groupNames: groupNames,
                engine: engine,
                timeout: timeout
            )
            if result.outcome == .busy {
                // The model was never asked (the latch is still held by an earlier item whose
                // engine outlived its timeout). Counting this as "no suggestion" would report
                // a batch that skipped work as complete.
                summary.notAttempted += 1
                continue
            }
            if result.outcome == .timedOut {
                summary.timedOut += 1
            }
            if result.suggestion.tags.isEmpty {
                summary.noSuggestion += 1
            } else {
                updated[target.group].snippets[target.snippet].tags = result.suggestion.tags
                summary.tagged += 1
            }
        }

        summary.elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        // The group half of a suggestion is deliberately ignored here. Moving snippets between
        // groups during a batch is not a tagging decision, and an import has just placed them
        // where the source file said they go.
        return (updated, summary)
    }
}
